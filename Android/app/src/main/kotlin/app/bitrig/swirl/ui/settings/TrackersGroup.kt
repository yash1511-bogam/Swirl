package app.bitrig.swirl.ui.settings

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import app.bitrig.swirl.R
import app.bitrig.swirl.engine.ExtraTrackerList
import app.bitrig.swirl.engine.remote.RemoteRight
import app.bitrig.swirl.engine.trackerAddresses
import app.bitrig.swirl.store.extraTrackerList
import app.bitrig.swirl.store.setTrackers
import app.bitrig.swirl.store.updateExtraTrackers
import app.bitrig.swirl.system.Format
import app.bitrig.swirl.ui.AppModel
import app.bitrig.swirl.ui.parts.AlertDialog
import app.bitrig.swirl.ui.parts.Group
import app.bitrig.swirl.ui.parts.LinkRow
import app.bitrig.swirl.ui.parts.OutlinedTextField
import app.bitrig.swirl.ui.parts.SwitchRow
import app.bitrig.swirl.ui.parts.TextButton
import app.bitrig.swirl.ui.parts.TextDialog
import app.bitrig.swirl.ui.parts.readable
import app.bitrig.swirl.ui.remote.shownRight
import kotlinx.coroutines.launch

/**
 * Trackers on the Advanced page: whether trackers are asked about paused transfers, and extra trackers for new public
 * transfers, from a list of one's own and one that's fetched from an address every day.
 */
@Composable
fun TrackersGroup(app: AppModel) {
  val settings by app.settings.state.collectAsStateWithLifecycle()
  val trackers = settings.trackers
  val scope = rememberCoroutineScope()
  // The shown device's: a server changes them for a device that manages it, and loads its list again for one that may control it.
  val mayChange = mayChangeSettings(app)
  val mayControl = shownRight(app) >= RemoteRight.control
  val chosen by app.swirl.remote.chosen.collectAsStateWithLifecycle()
  var list by remember { mutableStateOf(ExtraTrackerList()) }
  var isUpdating by remember { mutableStateOf(false) }
  var isEditingList by remember { mutableStateOf(false) }
  var isEditingAddress by remember { mutableStateOf(false) }
  LaunchedEffect(chosen) { list = runCatching { app.swirl.extraTrackerList() }.getOrDefault(ExtraTrackerList()) }
  // From the address in the settings without one, which is all a device that may only control a server can ask for.
  fun update(address: String?) {
    if (isUpdating) return
    isUpdating = true
    scope.launch {
      list = runCatching { app.swirl.updateExtraTrackers(address) }.getOrDefault(list)
      isUpdating = false
    }
  }
  val status = list.problem ?: list.updated?.takeIf { trackers.listAddress.isNotEmpty() }?.let { stringResource(R.string.extra_list_status, list.trackers.size, Format.agoInside(it)) }
  ServerSettings(app) { Group(Modifier.readable(), stringResource(R.string.trackers), stringResource(R.string.tracker_settings_note)) {
    row {
      SwitchRow(stringResource(R.string.ask_about_paused), trackers.asksAboutStopped, icon = R.drawable.ic_tracker) {
        app.settings.setTrackers(trackers.copy(asksAboutStopped = it))
      }
    }
    row {
      SwitchRow(stringResource(R.string.add_extra_trackers), trackers.addsExtraTrackers, icon = R.drawable.ic_add_link) {
        app.settings.setTrackers(trackers.copy(addsExtraTrackers = it))
      }
    }
    if (trackers.addsExtraTrackers) {
      row { LinkRow(stringResource(R.string.extra_trackers), trackers.extraTrackers.size.toString(), R.drawable.ic_tracker, isEnabled = mayChange) { isEditingList = true } }
      row { LinkRow(stringResource(R.string.update_list_from), trackers.listAddress.ifEmpty { null }, R.drawable.ic_link, isEnabled = mayChange) { isEditingAddress = true } }
      if (trackers.listAddress.isNotEmpty()) {
        row { LinkRow(stringResource(R.string.update_now), status, R.drawable.ic_refresh, isEnabled = !isUpdating && mayControl) { update(null) } }
      }
    }
  } }
  if (isEditingList) ExtraTrackersDialog(trackers.extraTrackers.joinToString("\n"), { isEditingList = false }) {
    isEditingList = false
    app.settings.setTrackers(trackers.copy(extraTrackers = trackerAddresses(it)))
  }
  if (isEditingAddress) TextDialog(
    stringResource(R.string.update_list_from), trackers.listAddress, stringResource(R.string.update_list_from), stringResource(R.string.save), { isEditingAddress = false },
    hint = "https://example.org/trackers.txt", isValid = { it.isBlank() || it.trim().startsWith("http", ignoreCase = true) }) {
    isEditingAddress = false
    app.settings.setTrackers(trackers.copy(listAddress = it))
    // The new address names a place for the device to visit, which needs as much as typing one does.
    if (it.isNotBlank()) update(it.trim())
  }
}

/** The extra trackers of one's own, one address on each line. */
@Composable
private fun ExtraTrackersDialog(text: String, dismiss: () -> Unit, done: (String) -> Unit) {
  var value by remember { mutableStateOf(text) }
  AlertDialog(
    close = dismiss,
    confirmButton = { TextButton({ done(value) }) { Text(stringResource(R.string.save)) } },
    dismissButton = { TextButton(dismiss) { Text(stringResource(R.string.cancel)) } },
    title = { Text(stringResource(R.string.extra_trackers)) },
    text = {
      Column(verticalArrangement = Arrangement.spacedBy(12.dp)) {
        Text(stringResource(R.string.one_address_per_line))
        OutlinedTextField(
          value, { value = it }, Modifier.fillMaxWidth(), label = { Text(stringResource(R.string.extra_trackers)) }, minLines = 4, maxLines = 10,
          keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Uri))
      }
    },
  )
}
