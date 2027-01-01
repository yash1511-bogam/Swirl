package app.bitrig.swirl.ui.backup

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.unit.dp
import app.bitrig.swirl.R
import app.bitrig.swirl.feel.LocalHaptics
import app.bitrig.swirl.system.BackupFiles
import app.bitrig.swirl.ui.AppModel
import app.bitrig.swirl.ui.add.MainButton
import app.bitrig.swirl.ui.add.Note
import app.bitrig.swirl.ui.cloud.SecretField
import app.bitrig.swirl.ui.parts.AlertDialog
import app.bitrig.swirl.ui.parts.Group
import app.bitrig.swirl.ui.parts.LinkRow
import app.bitrig.swirl.ui.parts.Sheet
import app.bitrig.swirl.ui.parts.TextButton
import app.bitrig.swirl.ui.remote.isServerPath
import app.bitrig.swirl.ui.remote.rememberServerPathPicker
import app.bitrig.swirl.ui.theme.LocalStatusColors

// A server's backups: they stay on the server. A new one goes into a folder there, always with a password, so that what it holds is
// never in the clear on the server's disk; an automatic copy is opened by its name; and a restore changes the server's library.

/** Where a new backup goes on the server: a file of Swirl's usual name in the folder that was chosen, or null for a folder that's no path. */
fun serverBackupPath(folder: String, name: String = BackupFiles.backupName()): String? {
  val clean = folder.trim()
  if (!isServerPath(clean) || name.isBlank() || '/' in name) return null
  return clean.trimEnd('/') + "/" + name
}

/** What a server's backup is made with: a password, typed twice, which the server needs, and a folder there, which it checks. */
@Composable
internal fun BackUpThereSheet(app: AppModel, close: () -> Unit, start: (path: String, password: String) -> Unit) {
  val server = app.swirl.remote.chosenServer?.name.orEmpty()
  var first by remember { mutableStateOf("") }
  var second by remember { mutableStateOf("") }
  var folder by remember { mutableStateOf(app.settings.values.backupFolderPath.ifEmpty { app.settings.values.downloadFolderPath }) }
  val pick = rememberServerPathPicker(app) { folder = it }
  val path = serverBackupPath(folder)
  val canStart = first.isNotEmpty() && first == second && path != null
  Sheet(
    stringResource(R.string.backup_sheet_title), close,
    bottom = { MainButton(stringResource(R.string.backup_sheet_title), R.drawable.ic_upload, canStart, R.drawable.ic_archive) { if (path != null) start(path, first) } },
  ) {
    Text(stringResource(R.string.remote_backup_password_note, server), color = MaterialTheme.colorScheme.onSurfaceVariant, style = MaterialTheme.typography.bodyMedium)
    Group {
      row { LinkRow(stringResource(R.string.remote_folder_on_server, server), folder.ifEmpty { stringResource(R.string.choose) }, R.drawable.ic_folder) { pick(folder.ifEmpty { null }) } }
    }
    SecretField(stringResource(R.string.field_password), first, "", true, false, true, { first = it }) {}
    SecretField(stringResource(R.string.repeat_password), second, "", true, true, true, { second = it }) { if (canStart) start(path, first) }
    if (first.isNotEmpty() && second.isNotEmpty() && first != second) Note(stringResource(R.string.passwords_differ), isWarning = true)
  }
}

/** Before a restore changes the server's library, it says so plainly, and only goes on once the person says yes. */
@Composable
internal fun RestoreThereDialog(server: String, close: () -> Unit, restore: () -> Unit) {
  val haptics = LocalHaptics.current
  // It can't be taken back once it's done.
  LaunchedEffect(Unit) { haptics.warning() }
  AlertDialog(
    close,
    confirmButton = {
      TextButton({
        close()
        restore()
      }) { Text(stringResource(R.string.restore_word), color = MaterialTheme.colorScheme.error) }
    },
    dismissButton = { TextButton(close) { Text(stringResource(R.string.cancel)) } },
    icon = { Icon(painterResource(R.drawable.ic_warning), null, tint = LocalStatusColors.current.warning) },
    title = { Text(stringResource(R.string.remote_restore_title, server)) },
    text = { Column(verticalArrangement = Arrangement.spacedBy(12.dp)) { Text(stringResource(R.string.remote_restore_warning, server)) } },
  )
}
