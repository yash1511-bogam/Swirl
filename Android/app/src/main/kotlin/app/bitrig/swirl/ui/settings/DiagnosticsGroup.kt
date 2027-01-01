package app.bitrig.swirl.ui.settings

import android.app.ActivityManager
import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import android.content.Intent
import android.os.Build
import android.os.PowerManager
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.produceState
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import app.bitrig.swirl.BuildConfig
import app.bitrig.swirl.R
import app.bitrig.swirl.engine.EngineClient
import app.bitrig.swirl.ui.AppModel
import app.bitrig.swirl.ui.parts.Button
import app.bitrig.swirl.ui.parts.Group
import app.bitrig.swirl.ui.parts.Sheet
import app.bitrig.swirl.ui.parts.LinkRow
import app.bitrig.swirl.ui.parts.OutlinedButton
import app.bitrig.swirl.ui.parts.readable
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive

/**
 * The diagnostics report, on the Advanced and Help pages: the person makes it, reads all of it, and shares it
 * themselves with the system's share sheet, or copies it. Nothing sends it by itself, and it has no names, addresses or links.
 * @param isHere Always this phone's, as in Help. Otherwise it's of the device the settings show: a server's describes the server and comes
 * without addresses and paths.
 */
@Composable
fun DiagnosticsGroup(app: AppModel, isHere: Boolean = false) {
  var isShown by remember { mutableStateOf(false) }
  Group(Modifier.readable(), stringResource(R.string.diagnostics_title), stringResource(R.string.diagnostics_note)) {
    row { LinkRow(stringResource(R.string.diagnostics_make), icon = R.drawable.ic_text_file) { isShown = true } }
  }
  if (isShown) DiagnosticsSheet(app, isHere) { isShown = false }
}

/** What the report says, or why it couldn't be made. */
private class Made(val text: String?, val problem: String?)

@Composable
private fun DiagnosticsSheet(app: AppModel, isHere: Boolean, close: () -> Unit) {
  val context = LocalContext.current
  val chosen by app.swirl.remote.chosen.collectAsStateWithLifecycle()
  val ofServer = chosen != null && !isHere
  val made by produceState<Made?>(null, ofServer) {
    value = try {
      val text = when {
        // The server describes itself and leaves out what a device would say about itself, so nothing about this phone goes there.
        ofServer -> app.swirl.stores.client.call("diagnostics.report").jsonObject["text"]?.jsonPrimitive?.contentOrNull
        chosen != null -> hereReport(app, context)
        else -> app.swirl.stores.client.call("diagnostics.report", "app" to appLine(), "system" to systemLine(), "device" to deviceLine(context))
          .jsonObject["text"]?.jsonPrimitive?.contentOrNull
      }
      Made(text, null)
    } catch (e: kotlinx.coroutines.CancellationException) {
      throw e
    } catch (e: Exception) {
      Made(null, e.localizedMessage ?: e.toString())
    }
  }
  val report = made?.text
  val note = if (ofServer) stringResource(R.string.remote_diagnostics_note, app.swirl.remote.chosenServer?.name.orEmpty()) else stringResource(R.string.diagnostics_sheet_note)
  Sheet(stringResource(R.string.diagnostics_title), close) {
    Text(note, color = MaterialTheme.colorScheme.onSurfaceVariant, style = MaterialTheme.typography.bodyMedium)
    Row(horizontalArrangement = Arrangement.spacedBy(12.dp)) {
      Button({ report?.let { share(context, it) } }, enabled = report != null) { Text(stringResource(R.string.share)) }
      OutlinedButton({ report?.let { copy(context, it) } }, enabled = report != null) { Text(stringResource(R.string.copy)) }
    }
    SelectionContainer {
      Text(report ?: made?.problem ?: stringResource(R.string.diagnostics_making), fontFamily = FontFamily.Monospace, style = MaterialTheme.typography.bodySmall)
    }
  }
}

private fun appLine() = "Swirl ${BuildConfig.VERSION_NAME} (${BuildConfig.VERSION_CODE})"

/** This phone's own report while a server is shown, from its own engine, as Help makes it. */
private suspend fun hereReport(app: AppModel, context: Context): String? {
  val arguments = EngineClient.json("app" to appLine(), "system" to systemLine(), "device" to deviceLine(context)).toString()
  val answer = withContext(Dispatchers.IO) { app.swirl.remote.callHere("diagnostics.report", arguments) } ?: return null
  val reply = EngineClient.json.parseToJsonElement(answer).jsonObject
  reply["error"]?.let { error -> throw IllegalStateException((error as? JsonObject)?.get("message")?.jsonPrimitive?.contentOrNull ?: answer) }
  return reply["ok"]?.jsonObject?.get("text")?.jsonPrimitive?.contentOrNull
}

private fun systemLine() = "Android ${Build.VERSION.RELEASE} (API ${Build.VERSION.SDK_INT})"

/** The maker matters, because some of them stop apps to save power, but nothing in it names the person. */
internal fun deviceLine(context: Context): String {
  val power = context.getSystemService(PowerManager::class.java)
  val memory = ActivityManager.MemoryInfo().also { context.getSystemService(ActivityManager::class.java)?.getMemoryInfo(it) }.totalMem
  val heat = when (power?.currentThermalStatus) {
    null, PowerManager.THERMAL_STATUS_NONE -> "nominal"
    PowerManager.THERMAL_STATUS_LIGHT, PowerManager.THERMAL_STATUS_MODERATE -> "fair"
    PowerManager.THERMAL_STATUS_SEVERE -> "serious"
    else -> "critical"
  }
  return listOfNotNull(
    "${Build.MANUFACTURER} ${Build.MODEL}",
    if (context.resources.configuration.smallestScreenWidthDp >= 600) "tablet" else "phone",
    Build.SUPPORTED_ABIS.firstOrNull(),
    "${memory / 1_073_741_824} GB memory",
    "${Runtime.getRuntime().availableProcessors()} cores",
    "heat $heat",
    "saving power".takeIf { power?.isPowerSaveMode == true },
    if (power?.isIgnoringBatteryOptimizations(context.packageName) == true) "battery not optimized" else "battery optimized",
  ).joinToString(", ")
}

private fun share(context: Context, report: String) {
  val send = Intent(Intent.ACTION_SEND).setType("text/plain").putExtra(Intent.EXTRA_TEXT, report)
    .putExtra(Intent.EXTRA_SUBJECT, context.getString(R.string.diagnostics_subject))
  context.startActivity(Intent.createChooser(send, null).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
}

private fun copy(context: Context, report: String) {
  context.getSystemService(ClipboardManager::class.java)?.setPrimaryClip(ClipData.newPlainText(context.getString(R.string.diagnostics_subject), report))
}
