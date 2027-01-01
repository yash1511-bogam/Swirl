package app.swirl.bridge

import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.ServiceConnection
import android.net.LocalServerSocket
import android.net.LocalSocket
import android.os.Environment
import android.os.IBinder
import android.os.Parcel
import android.os.ParcelFileDescriptor
import android.os.Process
import android.system.Os
import android.system.OsConstants
import android.util.Log
import java.io.DataInputStream
import java.io.DataOutputStream
import java.io.File
import java.io.FileDescriptor
import java.io.IOException
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicLong
import kotlin.concurrent.thread

/**
 * Runs FFmpeg, for the engine and for yt-dlp, and yt-dlp itself, in processes that Android isolates, so that a manipulated
 * video or site that takes one over can't reach the library, the saved passwords or the network. Scripts/mobile-tools/sandbox.c
 * stands in for FFmpeg and ytdlp-sandbox.c for yt-dlp: they open what the job may use and hand it over here, on a socket that
 * only this app is answered on, and this starts a process of its own for each job and passes it on. Docs/SECURITY-MODEL.md
 * says what that protects.
 */
object ToolSandbox {
  /** The same as MediaRunner.sandbox in the engine. */
  const val NAME = "app.bitrig.swirl.sandbox"
  // The same limits as sandbox.c's and ytdlp-sandbox.c's. A request goes through Binder whole, which takes about a megabyte at most.
  private const val MAX_BYTES = 256 shl 10
  private const val MAX_DESCRIPTORS = 64
  private const val MAX_JOBS = 16
  private var server: LocalServerSocket? = null
  private val instances = AtomicLong()
  private val jobs = AtomicInteger()
  private val callbacks = Executors.newCachedThreadPool { Thread(it, "Sandbox").apply { isDaemon = true } }

  @Synchronized
  fun start(context: Context) {
    if (server != null) return
    val socket = runCatching { LocalServerSocket(NAME) }.getOrNull() ?: return
    server = socket
    val app = context.applicationContext
    thread(name = "Sandbox", isDaemon = true) {
      while (true) {
        val client = runCatching { socket.accept() }.getOrNull() ?: break
        thread(name = "Sandboxed tool", isDaemon = true) {
          // Only the kind of error: what it says can name the file or the address the tool worked on.
          client.use { runCatching { serve(app, it) }.onFailure { e -> Log.w("Swirl", "A sandboxed tool failed: ${e.javaClass.name}") } }
        }
      }
    }
  }

  /**
   * What a tool that was taken over could do in the isolated process: each of these tried there, with what came of it. Only
   * debug builds answer. For the instrumented test.
   */
  fun probe(context: Context, paths: List<String>, port: Int, key: String): List<String> = withService(context.applicationContext) { binder ->
    val data = Parcel.obtain()
    val reply = Parcel.obtain()
    try {
      data.writeInterfaceToken(ToolCalls.NAME)
      data.writeStringList(paths)
      data.writeInt(port)
      data.writeString(NAME)
      data.writeString(key)
      binder.transact(ToolCalls.PROBE, data, reply, 0)
      reply.readException()
      reply.createStringArrayList().orEmpty()
    } finally {
      data.recycle()
      reply.recycle()
    }
  } ?: throw IOException("The sandbox didn't start.")

  private fun serve(context: Context, client: LocalSocket) {
    // Any app can find the socket, but only this one is answered.
    if (client.peerCredentials.uid != Process.myUid()) return
    val output = DataOutputStream(client.outputStream)
    if (jobs.incrementAndGet() > MAX_JOBS) {
      jobs.decrementAndGet()
      return refuse(output, "Too many conversions are running at once.")
    }
    try {
      client.soTimeout = 10_000
      val job = Job.read(DataInputStream(client.inputStream), client)
      job.use {
        if (it.tool == YTDLP && !namesOnlyMedia(it, appFolders(context))) return refuse(output, "yt-dlp was to get more of the app's files than its own.")
        run(context, client, it, output)
      }
    } finally {
      jobs.decrementAndGet()
    }
  }

  private fun run(context: Context, client: LocalSocket, job: Job, output: DataOutputStream) {
    val answered = withService(context, job.tool) { binder ->
      val pid = call(binder, ToolCalls.RUN) { data ->
        data.writeString(job.tool)
        texts(data, job.arguments)
        texts(data, job.environment)
        data.writeIntArray(job.targets)
        for (descriptor in job.descriptors) data.writeFileDescriptor(descriptor.fileDescriptor)
      }
      if (pid <= 0) return@withService refuse(output, "${job.title} couldn't start in its sandbox (${-pid}).")
      // The sandbox has its own copies now.
      job.close()
      val isOver = AtomicBoolean(false)
      client.soTimeout = 0
      // What the program that stands in for the tool receives goes on to it. When that program is gone, so is the tool.
      thread(name = "Sandbox signals", isDaemon = true) {
        val input = DataInputStream(client.inputStream)
        while (!isOver.get()) {
          val number = runCatching { if (input.readUnsignedByte() == 'k'.code) input.readInt() else OsConstants.SIGKILL }.getOrDefault(OsConstants.SIGKILL)
          if (isOver.get()) break
          quietly { call(binder, ToolCalls.SIGNAL) { it.writeInt(pid); it.writeInt(number) } }
          if (number == OsConstants.SIGKILL) break
        }
      }
      // A process that Android ended, or that ended by itself, was killed.
      val status = runCatching { call(binder, ToolCalls.WAIT) { it.writeInt(pid) } }.getOrDefault(OsConstants.SIGKILL)
      isOver.set(true)
      val signal = status and 0x7f
      when {
        status < 0 -> refuse(output, "${job.title}'s sandbox lost track of it.")
        signal == 0 -> answer(output, 'x', (status shr 8) and 0xff)
        else -> answer(output, 's', signal)
      }
    }
    if (answered == null) refuse(output, "Android didn't start the sandbox for ${job.title}.")
  }

  /** Binds a process of its own, does the work, and lets it go, which ends it. Null if it didn't start. */
  private fun <T> withService(context: Context, tool: String = "ffmpeg", work: (IBinder) -> T): T? {
    val connection = Connection()
    val intent = Intent(context, ToolService::class.java)
    val name = tool + instances.incrementAndGet()
    val isBound = runCatching { context.bindIsolatedService(intent, Context.BIND_AUTO_CREATE, name, callbacks, connection) }.getOrDefault(false)
    try {
      if (!isBound) return null
      return connection.await()?.let(work)
    } finally {
      if (isBound) quietly { context.unbindService(connection) }
    }
  }

  private fun call(binder: IBinder, code: Int, write: (Parcel) -> Unit): Int {
    val data = Parcel.obtain()
    val reply = Parcel.obtain()
    try {
      data.writeInterfaceToken(ToolCalls.NAME)
      write(data)
      if (!binder.transact(code, data, reply, 0)) return -OsConstants.EPERM
      reply.readException()
      return reply.readInt()
    } finally {
      data.recycle()
      reply.recycle()
    }
  }

  private fun texts(data: Parcel, texts: List<ByteArray>) {
    data.writeInt(texts.size)
    for (text in texts) data.writeByteArray(text)
  }

  private fun answer(output: DataOutputStream, kind: Char, value: Int) {
    quietly {
      output.writeByte(kind.code)
      output.writeInt(value)
      output.flush()
    }
  }

  private fun refuse(output: DataOutputStream, why: String) {
    val text = why.toByteArray()
    quietly {
      output.writeByte('e'.code)
      output.writeInt(text.size)
      output.write(text)
      output.flush()
    }
  }

  private class Connection : ServiceConnection {
    private val ready = CountDownLatch(1)
    @Volatile private var binder: IBinder? = null

    override fun onServiceConnected(name: ComponentName, service: IBinder) {
      binder = service
      ready.countDown()
    }

    override fun onServiceDisconnected(name: ComponentName) = ready.countDown()
    override fun onBindingDied(name: ComponentName) = ready.countDown()
    override fun onNullBinding(name: ComponentName) = ready.countDown()

    fun await(): IBinder? = if (ready.await(20, TimeUnit.SECONDS)) binder else null
  }

  /**
   * What sandbox.c and ytdlp-sandbox.c send: a mark that says which tool, the arguments, the variables, the numbers the
   * descriptors get, and then each of them.
   */
  internal class Job(val tool: String, val arguments: List<ByteArray>, val environment: List<ByteArray>, val targets: IntArray, val descriptors: List<ParcelFileDescriptor>) :
    AutoCloseable {
    /** The tool's name in messages. */
    val title get() = if (tool == YTDLP) "yt-dlp" else "FFmpeg"

    override fun close() {
      for (descriptor in descriptors) quietly { descriptor.close() }
    }

    companion object {
      /** The tools, by the marks their stand-ins send. */
      private val MARKS = mapOf("SWF1" to "ffmpeg", "SWY1" to YTDLP)

      /** Everything before the descriptors, checked. Null as the descriptors until they're there. */
      fun head(input: DataInputStream): Job {
        val mark = ByteArray(4).also(input::readFully)
        val tool = MARKS[String(mark, Charsets.ISO_8859_1)] ?: throw IOException("Not a request for a tool")
        var total = 0
        fun texts(): List<ByteArray> {
          val count = input.readInt()
          if (count !in 0..4096) throw IOException("Too many parts")
          return List(count) {
            val size = input.readInt()
            total += size
            if (size !in 0..MAX_BYTES || total > MAX_BYTES) throw IOException("A request that's too long")
            ByteArray(size).also(input::readFully)
          }
        }
        val arguments = texts()
        val environment = texts()
        val count = input.readInt()
        if (count !in 0..MAX_DESCRIPTORS) throw IOException("Too many descriptors")
        val targets = IntArray(count) { input.readInt() }
        if (targets.any { it !in 0..1023 } || targets.toSet().size != count) throw IOException("Descriptors with wrong numbers")
        return Job(tool, arguments, environment, targets, emptyList())
      }

      fun read(input: DataInputStream, client: LocalSocket): Job {
        val head = head(input)
        val descriptors = ArrayList<ParcelFileDescriptor>(head.targets.size)
        try {
          // Each comes with a byte of its own: its place in the list.
          for (index in head.targets.indices) {
            val tag = input.readUnsignedByte()
            val received: Array<FileDescriptor>? = client.ancillaryFileDescriptors
            try {
              if (tag != (index and 0xff) || received == null || received.size != 1) throw IOException("A descriptor is missing")
              descriptors += ParcelFileDescriptor.dup(received[0])
            } finally {
              received?.forEach { quietly { Os.close(it) } }
            }
          }
        } catch (e: IOException) {
          for (descriptor in descriptors) quietly { descriptor.close() }
          throw e
        }
        return Job(head.tool, head.arguments, head.environment, head.targets, descriptors)
      }
    }
  }

  /** ToolService's name for yt-dlp. */
  internal const val YTDLP = "ytdlp"

  /** Where the engine keeps what yt-dlp works on, within the app's data folder (EngineOptions.kt, and Engine.swift's "Media"). */
  internal const val MEDIA = "files/engine/Media"

  /**
   * Whether a yt-dlp job names, of this app's own files, only what's in the engine's folder for videos: the run's own folder,
   * the download's, the cache and a lookup. Never the library, the saved passwords, the settings or the downloads. `app` are
   * the app's folders, by each name they have. ytdlp-sandbox.c only hands that much on; this makes sure of it.
   */
  internal fun namesOnlyMedia(job: Job, app: List<String>): Boolean = (job.arguments + job.environment).all { bytes ->
    val text = String(bytes, Charsets.UTF_8)
    app.all { folder ->
      var at = text.indexOf(folder)
      var isFine = true
      while (at >= 0 && isFine) {
        // The path that starts there, up to what ends one in an argument or a variable.
        val path = text.substring(at).takeWhile { it !in " =:,;\"'\n" }
        isFine = path.startsWith("$folder/$MEDIA/") && "/../" !in "$path/" && "/./" !in "$path/"
        at = text.indexOf(folder, at + folder.length)
      }
      isFine
    }
  }

  /** The app's own folders by each of their names, which only the media folder of may reach yt-dlp. */
  private fun appFolders(context: Context): List<String> {
    val data = context.dataDir
    val protected = context.createDeviceProtectedStorageContext().dataDir
    val external = context.getExternalFilesDir(null)?.parentFile
    return listOfNotNull(data.path, data.canonicalPath, File(Environment.getDataDirectory(), "data/${context.packageName}").path, protected.path, protected.canonicalPath, external?.path).distinct()
  }
}
