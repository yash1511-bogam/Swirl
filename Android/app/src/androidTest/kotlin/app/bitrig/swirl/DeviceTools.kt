package app.bitrig.swirl

import android.app.Activity
import android.content.Context
import android.content.Intent
import android.os.ParcelFileDescriptor
import app.bitrig.swirl.store.Swirl
import kotlinx.coroutines.runBlocking
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import kotlinx.serialization.json.longOrNull

/**
 * What the tests on real devices share: the system's shell, as `adb shell` has it, the app's own engine in this
 * process, and a transfer of a torrent that a computer on the same network seeds, whose magnet link the run is given with
 * `-e swirl.link <link>`. See Docs/BUILDING.md.
 */
internal object Device {
  val instrumentation get() = SandboxTestRunner.current
  val context: Context get() = instrumentation.targetContext
  val swirl get() = Swirl.get(context)
  val link: String? get() = SandboxTestRunner.given.getString("swirl.link")?.takeIf { it.startsWith("magnet:") }

  /** Runs a command as the shell does, and returns what it printed. */
  fun shell(command: String): String {
    val output = instrumentation.uiAutomation.executeShellCommand(command)
    return ParcelFileDescriptor.AutoCloseInputStream(output).bufferedReader().use { it.readText() }
  }

  /** The app in front, as when the person opens it, so that it may start its service for transfers. */
  fun launch(): Activity {
    // The one of an earlier test goes first: one that's already there isn't started, and waiting for that never ends.
    opened?.let { earlier -> instrumentation.runOnMainSync { earlier.finishAndRemoveTask() } }
    if (opened != null) waitUntil(10) { opened?.isDestroyed != false }
    return instrumentation.startActivitySync(Intent(context, MainActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP)).also { opened = it }
  }
  private var opened: Activity? = null

  fun call(method: String, vararg arguments: Pair<String, Any?>): JsonElement = runBlocking { swirl.stores.client.call(method, *arguments) }

  fun addLink(): String = call("torrent.addMagnet", "uri" to link).jsonObject["id"]?.jsonPrimitive?.contentOrNull ?: error("No transfer was added")

  private fun snapshot(id: String) = call("torrent.details", "id" to id).jsonObject["snapshot"]?.jsonObject

  fun downloaded(id: String): Long = snapshot(id)?.get("downloadedTotal")?.jsonPrimitive?.longOrNull ?: 0

  fun isComplete(id: String): Boolean = (snapshot(id)?.get("progress")?.jsonPrimitive?.contentOrNull?.toDoubleOrNull() ?: 0.0) >= 1.0

  fun remove(id: String) = runCatching { call("torrent.remove", "ids" to listOf(id), "deleteData" to true) }

  /** Waits up to `seconds` for `condition`, asking once a second. */
  fun waitUntil(seconds: Int, condition: () -> Boolean): Boolean {
    repeat(seconds) {
      if (condition()) return true
      Thread.sleep(1_000)
    }
    return condition()
  }
}
