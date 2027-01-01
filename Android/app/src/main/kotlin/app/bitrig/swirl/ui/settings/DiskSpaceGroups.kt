package app.bitrig.swirl.ui.settings

import androidx.compose.foundation.lazy.LazyListScope
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import app.bitrig.swirl.R
import app.bitrig.swirl.engine.DiskSettings
import app.bitrig.swirl.system.Folders
import app.bitrig.swirl.system.Format
import app.bitrig.swirl.ui.AppModel
import app.bitrig.swirl.ui.parts.ChoiceRow
import app.bitrig.swirl.ui.parts.Group
import app.bitrig.swirl.ui.parts.LinkRow
import app.bitrig.swirl.ui.parts.LocalMayChange
import app.bitrig.swirl.ui.parts.SwitchRow
import app.bitrig.swirl.ui.parts.readable
import app.bitrig.swirl.ui.shell.rememberFolderPicker

/** Writing to disk on the Downloads page (D1): reserving space, what's kept free, and a folder and an ending for unfinished downloads. */
fun LazyListScope.diskSpaceItems(app: AppModel) {
  // They're the server's while one is shown.
  item { ServerSettings(app) { DiskSpaceGroup(app) } }
  item { ServerSettings(app) { UnfinishedGroup(app) } }
}

@Composable
private fun DiskSpaceGroup(app: AppModel) {
  val settings by app.settings.state.collectAsStateWithLifecycle()
  val disk = settings.disk
  val note = stringResource(
    when (disk.reservation) {
      "off" -> R.string.reservation_off_note
      "full" -> R.string.reservation_full_note
      else -> R.string.reservation_quick_note
    })
  Group(Modifier.readable(), stringResource(R.string.disk_space), note + "\n\n" + stringResource(R.string.keep_free_note)) {
    row {
      ChoiceRow(stringResource(R.string.reserve_space), DiskSettings.reservations, disk.reservation, { stringResource(reservationName(it)) }) {
        app.settings.setDisk(disk.copy(reservation = it))
      }
    }
    row {
      // A value from another device that isn't one of these is still shown.
      val choices = (DiskSettings.reserveChoices + disk.reserve).distinct().sorted()
      ChoiceRow(stringResource(R.string.keep_free), choices, disk.reserve, { if (it == 0L) stringResource(R.string.nothing) else Format.bytes(it) }) {
        app.settings.setDisk(disk.copy(reserve = it))
      }
    }
  }
}

@Composable
private fun UnfinishedGroup(app: AppModel) {
  val settings by app.settings.state.collectAsStateWithLifecycle()
  val context = LocalContext.current
  val disk = settings.disk
  val pick = rememberFolderPicker(app, server = true) { path -> if (path != null) app.settings.setDisk(app.settings.values.disk.copy(unfinishedFolder = path)) }
  Group(Modifier.readable(), footer = stringResource(R.string.unfinished_note)) {
    row {
      SwitchRow(stringResource(R.string.unfinished_elsewhere), disk.unfinishedFolder != null) { isOn ->
        if (isOn) pick() else app.settings.setDisk(disk.copy(unfinishedFolder = null))
      }
    }
    disk.unfinishedFolder?.let { folder ->
      row { LinkRow(stringResource(R.string.unfinished_downloads), Folders.title(context, folder), R.drawable.ic_folder, isEnabled = LocalMayChange.current) { pick() } }
    }
    row {
      SwitchRow(stringResource(R.string.add_part_ending), disk.partEnding != null) { isOn ->
        app.settings.setDisk(disk.copy(partEnding = if (isOn) DiskSettings.PART_ENDING else null))
      }
    }
  }
}

private fun reservationName(mode: String) = when (mode) {
  "off" -> R.string.off
  "full" -> R.string.reservation_full
  else -> R.string.reservation_quick
}
