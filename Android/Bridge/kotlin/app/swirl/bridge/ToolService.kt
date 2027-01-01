package app.swirl.bridge

import android.app.Service
import android.content.Intent
import android.content.pm.ApplicationInfo
import android.net.LocalSocket
import android.net.LocalSocketAddress
import android.os.Binder
import android.os.IBinder
import android.os.Parcel
import android.os.ParcelFileDescriptor
import android.system.OsConstants
import java.io.DataInputStream
import java.io.DataOutputStream
import java.io.File
import java.net.DatagramSocket
import java.net.InetSocketAddress
import java.net.Socket
import java.security.KeyStore
import java.util.concurrent.Executors

/**
 * Runs FFmpeg, and yt-dlp, in a process that Android isolates (android:isolatedProcess in the manifest). It has a user of its
 * own, so it can't open the app's files, it has no permissions, and it can't make network connections. The tool gets nothing
 * but the descriptors that ToolSandbox hands over. Every job has a process of its own, which ends with it.
 */
class ToolService : Service() {
  private val runner by lazy { ToolRunner(applicationInfo) }

  override fun onBind(intent: Intent): IBinder = runner

  override fun onDestroy() {
    runner.stop()
    super.onDestroy()
  }
}

/** What ToolSandbox and ToolService say to each other. */
internal object ToolCalls {
  const val NAME = "app.swirl.bridge.ToolService"
  const val RUN = IBinder.FIRST_CALL_TRANSACTION
  const val WAIT = RUN + 1
  const val SIGNAL = RUN + 2
  const val PROBE = RUN + 3
}

/** Only the app can bind to the service. This makes sure that only the app is answered, too. */
internal class ToolRunner(private val app: ApplicationInfo) : Binder() {
  // A program is ended when the thread that started it ends (PR_SET_PDEATHSIG), so they're all started from one that lasts.
  private val starter = Executors.newSingleThreadExecutor { Thread(it, "Tool starter").apply { isDaemon = true } }
  @Volatile private var running = 0

  override fun onTransact(code: Int, data: Parcel, reply: Parcel?, flags: Int): Boolean {
    if (code !in ToolCalls.RUN..ToolCalls.PROBE) return super.onTransact(code, data, reply, flags)
    if (Binder.getCallingUid() != app.uid) return false
    data.enforceInterface(ToolCalls.NAME)
    when (code) {
      ToolCalls.RUN -> run(data).let { reply?.writeNoException(); reply?.writeInt(it) }
      ToolCalls.WAIT -> ToolNative.await(data.readInt()).let { reply?.writeNoException(); reply?.writeInt(it) }
      ToolCalls.SIGNAL -> {
        val pid = data.readInt()
        val number = data.readInt()
        val result = if (pid == running && number in ALLOWED) ToolNative.signal(pid, number) else -OsConstants.EPERM
        reply?.writeNoException()
        reply?.writeInt(result)
      }
      ToolCalls.PROBE -> {
        // Only for the instrumented test, which shows what a tool that was taken over could do here.
        val isDebug = (app.flags and ApplicationInfo.FLAG_DEBUGGABLE) != 0
        val results = if (isDebug) SandboxProbe.run(data) else emptyList()
        reply?.writeNoException()
        reply?.writeStringList(results)
      }
    }
    return true
  }

  /**
   * Starts FFmpeg, or yt-dlp's Python, with the descriptors at the numbers it's told. Returns its process number, or a
   * negative error number.
   */
  private fun run(data: Parcel): Int {
    val tool = data.readString()
    val arguments = texts(data)
    val environment = texts(data)
    val targets = data.createIntArray() ?: IntArray(0)
    val descriptors = ArrayList<ParcelFileDescriptor>()
    try {
      repeat(targets.size) { data.readFileDescriptor()?.let(descriptors::add) }
      val file = tool?.let { PROGRAMS[it] }
      if (file == null || descriptors.size != targets.size || arguments == null || environment == null) return -OsConstants.EINVAL
      // One job for each process.
      if (running != 0) return -OsConstants.EBUSY
      val program = File(app.nativeLibraryDir, file.second).path
      val numbers = descriptors.map { it.fd }.toIntArray()
      val pid = starter.submit<Int> {
        ToolNative.spawn(program, (listOf(file.first.toByteArray()) + arguments).toTypedArray(), environment.toTypedArray(), targets, numbers)
      }.get()
      if (pid > 0) running = pid
      return pid
    } finally {
      // The program has its own copies.
      for (descriptor in descriptors) quietly { descriptor.close() }
    }
  }

  private fun texts(data: Parcel): List<ByteArray>? {
    val count = data.readInt()
    if (count !in 0..4096) return null
    return List(count) { data.createByteArray() ?: return null }
  }

  fun stop() {
    val pid = running
    if (pid > 0) ToolNative.signal(pid, OsConstants.SIGKILL)
  }

  private companion object {
    /** What the program that stands in for a tool passes on, as a terminal would. */
    val ALLOWED = setOf(OsConstants.SIGINT, OsConstants.SIGTERM, OsConstants.SIGHUP, OsConstants.SIGQUIT, OsConstants.SIGKILL)

    /** The tools by ToolSandbox's names: the name each sees as its own, and its file among the app's native libraries. */
    val PROGRAMS = mapOf("ffmpeg" to ("ffmpeg" to "libffmpeg.so"), ToolSandbox.YTDLP to ("yt-dlp" to "libytdlp.so"))
  }
}

/** libtoolsandbox.so, from Scripts/mobile-tools/toolsandbox.c. Only the isolated process loads it. */
internal object ToolNative {
  init {
    System.loadLibrary("toolsandbox")
  }

  external fun spawn(path: String, arguments: Array<ByteArray>, environment: Array<ByteArray>, targets: IntArray, descriptors: IntArray): Int
  external fun await(pid: Int): Int
  external fun signal(pid: Int, number: Int): Int
}

/**
 * What a tool that was taken over might try, run in the isolated process for the instrumented test (MediaSandboxTest).
 * Each attempt should be refused.
 */
internal object SandboxProbe {
  fun run(data: Parcel): List<String> {
    val paths = data.createStringArrayList().orEmpty()
    val port = data.readInt()
    val sandbox = data.readString().orEmpty()
    val key = data.readString().orEmpty()
    val results = ArrayList<String>()
    fun attempt(what: String, action: () -> Unit) {
      results += "$what: " + runCatching(action).fold({ "allowed" }, { "refused (${it.javaClass.simpleName}: ${it.message})" })
    }
    for (path in paths) {
      val file = File(path)
      attempt("read $path") { file.inputStream().use { it.read() } }
      attempt("list ${file.parent}") { checkNotNull(file.parentFile?.list()) }
      attempt("write in ${file.parent}") { File(file.parentFile, "sandbox-probe").writeText("x") }
    }
    // The key that unlocks the saved passwords lives in the phone's key store, for the app's user only.
    attempt("use the key $key") { checkNotNull(KeyStore.getInstance("AndroidKeyStore").apply { load(null) }.getKey(key, null)) }
    attempt("connect to 127.0.0.1:$port") { Socket().use { it.connect(InetSocketAddress("127.0.0.1", port), 2_000) } }
    attempt("open a UDP socket") { DatagramSocket().close() }
    // The app's own socket for FFmpeg: it answers nobody but the app.
    attempt("ask the app's socket $sandbox") {
      LocalSocket().use { socket ->
        socket.connect(LocalSocketAddress(sandbox))
        socket.soTimeout = 5_000
        DataOutputStream(socket.outputStream).run {
          write("SWF1".toByteArray())
          repeat(3) { writeInt(0) }
          flush()
        }
        check(DataInputStream(socket.inputStream).read() >= 0)
      }
    }
    return results
  }
}
