package app.swirl.bridge

import android.content.Context
import android.net.LocalServerSocket
import android.net.LocalSocket
import android.os.Process
import android.util.Log
import androidx.javascriptengine.IsolateStartupParameters
import androidx.javascriptengine.JavaScriptSandbox
import java.io.DataInputStream
import java.io.DataOutputStream
import java.util.concurrent.TimeUnit
import kotlin.concurrent.thread

/**
 * Runs the scripts that sites such as YouTube need solved, for Scripts/mobile-tools/javascript.c. They come from the
 * web, so they run in Android's own sandbox: a separate process without network, files or access to this app.
 */
object ScriptRunner {
  /** The same as MediaRunner.scripts in the engine. */
  private const val NAME = "app.bitrig.swirl.scripts"
  private var server: LocalServerSocket? = null

  @Synchronized
  fun start(context: Context) {
    if (server != null || !JavaScriptSandbox.isSupported()) return
    val socket = runCatching { LocalServerSocket(NAME) }.getOrNull() ?: return
    server = socket
    val app = context.applicationContext
    thread(name = "Scripts", isDaemon = true) {
      while (true) {
        val client = runCatching { socket.accept() }.getOrNull() ?: break
        // Only the kind of error: what it says can be the address of the site whose script it was.
        thread(name = "Script", isDaemon = true) { client.use { runCatching { answer(app, it) }.onFailure { e -> Log.w("Swirl", "A script failed: ${e.javaClass.name}") } } }
      }
    }
  }

  private fun answer(context: Context, client: LocalSocket) {
    // Any app can find the socket, but only this one is answered.
    if (client.peerCredentials.uid != Process.myUid()) return
    client.soTimeout = 10_000
    val input = DataInputStream(client.inputStream)
    val size = input.readInt()
    require(size in 0..(32 shl 20))
    val script = String(ByteArray(size).also(input::readFully))
    val result = runCatching { run(context, script) }
    val answer = (result.getOrNull() ?: result.exceptionOrNull()?.message.orEmpty()).toByteArray()
    DataOutputStream(client.outputStream).run {
      writeByte(if (result.isSuccess) 1 else 0)
      writeInt(answer.size)
      write(answer)
      flush()
    }
  }

  /** What the script prints is what matters, as with any program. */
  private fun run(context: Context, script: String): String {
    val sandbox = JavaScriptSandbox.createConnectedInstanceAsync(context).get(20, TimeUnit.SECONDS)
    try {
      val limits = IsolateStartupParameters()
      // Older versions of the sandbox have a limit of their own, which is enough for most scripts.
      if (sandbox.isFeatureSupported(JavaScriptSandbox.JS_FEATURE_EVALUATE_WITHOUT_TRANSACTION_LIMIT)) limits.maxEvaluationReturnSizeBytes = 16 shl 20
      sandbox.createIsolate(limits).use { isolate ->
        val quiet = "const __out=[];const print=(...a)=>{__out.push(a.join(' '))};" +
          "globalThis.console={log:print,error(){},warn(){},info(){},debug(){}};"
        isolate.evaluateJavaScriptAsync(quiet).get(5, TimeUnit.SECONDS)
        isolate.evaluateJavaScriptAsync(script).get(60, TimeUnit.SECONDS)
        return isolate.evaluateJavaScriptAsync("__out.join('\\n')").get(10, TimeUnit.SECONDS) + "\n"
      }
    } finally {
      sandbox.close()
    }
  }
}
