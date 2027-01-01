package app.bitrig.swirl.ui.detail

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.res.pluralStringResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.unit.dp
import app.bitrig.swirl.R
import app.bitrig.swirl.engine.Tracker
import app.bitrig.swirl.feel.LocalHaptics
import app.bitrig.swirl.store.replaceTracker
import app.bitrig.swirl.ui.AppModel
import app.bitrig.swirl.ui.parts.AlertDialog
import app.bitrig.swirl.ui.parts.OutlinedTextField
import app.bitrig.swirl.ui.parts.TextButton
import kotlinx.coroutines.launch

/** One line for each kind of address, when the tracker is announced to over both (BEP 7). */
@Composable
internal fun familyLines(tracker: Tracker): List<String> {
  if (tracker.families.size < 2) return emptyList()
  return tracker.families.map { family ->
    val words = when (family.state) {
      Tracker.State.working -> pluralStringResource(R.plurals.peers_received, family.peersReceived, family.peersReceived)
      Tracker.State.updating -> stringResource(R.string.announcing)
      Tracker.State.failed -> family.message ?: stringResource(R.string.tracker_failed)
      Tracker.State.notContacted -> stringResource(R.string.not_contacted)
      Tracker.State.disabled -> stringResource(R.string.disabled)
    }
    "${if (family.family == "ipv6") "IPv6" else "IPv4"} · $words"
  }
}

/** The tracker's address has a login, which only the tracker gets. */
@Composable
internal fun LoginMark() = Icon(painterResource(R.drawable.ic_lock), stringResource(R.string.has_login), Modifier.size(14.dp), MaterialTheme.colorScheme.onSurfaceVariant)

/** Gives one tracker another address in every transfer that has it, such as when a tracker moved. Its login stays unless the new address has one. */
@Composable
internal fun TrackerAddressDialog(app: AppModel, tracker: Tracker, close: () -> Unit) {
  val scope = rememberCoroutineScope()
  val haptics = LocalHaptics.current
  var address by rememberSaveable(tracker.url) { mutableStateOf(tracker.url) }
  var isChanging by remember { mutableStateOf(false) }
  val trimmed = address.trim()
  val isValid = trackerAddress.matches(trimmed) && trimmed != tracker.url
  fun change() {
    if (!isValid || isChanging) return
    isChanging = true
    scope.launch {
      val count = runCatching { app.swirl.replaceTracker(tracker.url, trimmed) }.getOrDefault(0)
      if (count > 0) haptics.success() else haptics.failure()
      app.news.tryEmit(app.localized.getString(R.string.transfers_changed, count))
      close()
    }
  }
  AlertDialog(
    close = close,
    confirmButton = { TextButton(::change, enabled = isValid && !isChanging) { Text(stringResource(R.string.change_everywhere)) } },
    dismissButton = { TextButton(close) { Text(stringResource(R.string.cancel)) } },
    title = { Text(stringResource(R.string.change_tracker_address)) },
    text = {
      Column(verticalArrangement = Arrangement.spacedBy(12.dp)) {
        Text(stringResource(R.string.change_tracker_note))
        OutlinedTextField(
          address, { address = it }, Modifier.fillMaxWidth(), label = { Text(stringResource(R.string.new_address)) }, singleLine = true,
          keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Uri, imeAction = ImeAction.Done), keyboardActions = KeyboardActions(onDone = { change() }))
      }
    },
  )
}
