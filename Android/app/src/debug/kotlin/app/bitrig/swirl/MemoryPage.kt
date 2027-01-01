package app.bitrig.swirl

import android.os.Bundle
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.compose.foundation.clickable
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.semantics.Role
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import app.bitrig.swirl.store.Swirl
import app.bitrig.swirl.system.Format
import app.bitrig.swirl.system.attempt
import app.bitrig.swirl.ui.parts.Group
import app.bitrig.swirl.ui.parts.ListPage
import app.bitrig.swirl.ui.parts.Row
import app.bitrig.swirl.ui.theme.SwirlTheme
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.booleanOrNull
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.longOrNull

/**
 * Who's using how much of the engine's memory, every second, with buttons that play Android's warnings. Only in debug
 * builds, so its words aren't translated:
 *
 *     adb shell am start -n app.bitrig.swirl/.MemoryPage
 */
class MemoryPage : ComponentActivity() {
  override fun onCreate(savedInstanceState: Bundle?) {
    super.onCreate(savedInstanceState)
    enableEdgeToEdge()
    val swirl = Swirl.get(this)
    setContent {
      val prefs by swirl.prefs.state.collectAsStateWithLifecycle()
      val settings by swirl.settings.state.collectAsStateWithLifecycle()
      SwirlTheme(prefs, settings.appearance, { swirl.prefs.values.haptics }) { MemoryList(swirl, ::finish) }
    }
  }

  // The engine only runs while something needs it, and so does this page.
  override fun onStart() {
    super.onStart()
    Swirl.get(this).hold(REASON)
  }

  override fun onStop() {
    Swirl.get(this).release(REASON)
    super.onStop()
  }

  private companion object {
    const val REASON = "memory page"
  }
}

@Composable
private fun MemoryList(swirl: Swirl, close: () -> Unit) {
  var usage by remember { mutableStateOf<JsonObject?>(null) }
  LaunchedEffect(Unit) {
    while (true) {
      attempt { usage = swirl.call("app.memoryUsage") as? JsonObject }
      delay(1_000)
    }
  }
  fun play(level: String) {
    swirl.scope.launch { attempt { swirl.call("app.memoryPressure", "level" to level) } }
  }
  ListPage("Memory", close) {
    usage?.let { report ->
      item {
        Group {
          row { Row("In use", detail = "${report.bytes("reserved")} of ${report.bytes("limit")}") }
          row { Row("Most on this device", detail = "${report.bytes("ceiling")} (${report.text("deviceClass")})") }
          row { Row("Highest so far", detail = report.bytes("peak")) }
          row { Row("Promised", detail = report.bytes("promised")) }
          row { Row("Waiting for room", detail = report.text("waiting")) }
          row { Row("System", detail = report.text("pressure")) }
        }
      }
      val uses = report["byUse"] as? JsonObject ?: JsonObject(emptyMap())
      if (uses.isNotEmpty()) item {
        Group(title = "By use") { uses.keys.sorted().forEach { use -> row { Row(use, detail = uses.bytes(use)) } } }
      }
      val holders = (report["holders"] as? List<*>).orEmpty().filterIsInstance<JsonObject>()
      if (holders.isNotEmpty()) item {
        Group(title = "By whom") {
          holders.forEach { holder ->
            val byUse = (holder["byUse"] as? JsonObject).orEmpty().entries.joinToString { "${it.key} ${Format.bytes((it.value as? JsonPrimitive)?.longOrNull ?: 0L)}" }
            val kind = if ((holder["isTransfer"] as? JsonPrimitive)?.booleanOrNull == true) "" else " · not a transfer"
            row { Row(holder.text("name"), detail = "${holder.bytes("reserved")} of ${holder.bytes("guaranteed")} promised$kind${if (byUse.isEmpty()) "" else "\n$byUse"}") }
          }
        }
      }
    }
    item {
      Group(footer = "A warning halves what may be used, a serious one leaves a quarter, and it grows back slowly when it's over.") {
        row { Row("Play a warning", Modifier.clickable(role = Role.Button) { play("warning") }) }
        row { Row("Play a serious warning", Modifier.clickable(role = Role.Button) { play("critical") }) }
        row { Row("Back to normal", Modifier.clickable(role = Role.Button) { play("normal") }) }
      }
    }
  }
}

private fun JsonObject.text(key: String) = (this[key] as? JsonPrimitive)?.contentOrNull ?: ""
private fun JsonObject.bytes(key: String) = Format.bytes((this[key] as? JsonPrimitive)?.longOrNull ?: 0L)
