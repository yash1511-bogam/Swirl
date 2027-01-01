package app.bitrig.swirl.ui.backup

import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.lifecycle.viewmodel.compose.viewModel
import app.bitrig.swirl.R
import app.bitrig.swirl.engine.BackupCopy
import app.bitrig.swirl.engine.BackupWork
import app.bitrig.swirl.feel.LocalHaptics
import app.bitrig.swirl.system.attempt
import app.bitrig.swirl.system.BackupFiles
import app.bitrig.swirl.system.Folders
import app.bitrig.swirl.system.Format
import app.bitrig.swirl.ui.AppModel
import app.bitrig.swirl.ui.add.MainButton
import app.bitrig.swirl.ui.add.Note
import app.bitrig.swirl.ui.cloud.SecretField
import app.bitrig.swirl.ui.parts.ActionIcon
import app.bitrig.swirl.ui.parts.AlertDialog
import app.bitrig.swirl.ui.parts.Bar
import app.bitrig.swirl.ui.parts.Group
import app.bitrig.swirl.ui.parts.LinkRow
import app.bitrig.swirl.ui.parts.ListPage
import app.bitrig.swirl.ui.parts.LoadingIndicator
import app.bitrig.swirl.ui.parts.Row
import app.bitrig.swirl.ui.parts.Sheet
import app.bitrig.swirl.ui.parts.StepperRow
import app.bitrig.swirl.ui.parts.SwitchRow
import app.bitrig.swirl.ui.parts.TextButton
import app.bitrig.swirl.ui.parts.readable
import app.bitrig.swirl.ui.remote.rememberServerPathPicker
import app.bitrig.swirl.ui.settings.ServerSettings
import app.bitrig.swirl.ui.settings.mayChangeSettings
import app.bitrig.swirl.ui.settings.serverSettingsNote
import app.bitrig.swirl.ui.settings.whoseSettingsWords
import app.bitrig.swirl.ui.shell.rememberFolderPicker
import app.bitrig.swirl.ui.theme.LocalStatusColors
import java.io.File

/**
 * Settings › Backup & Moving: a backup of everything in one file, automatic copies, restoring on this or another device, moving in
 * from qBittorrent, Transmission, Deluge and µTorrent, moving out, and repairing a damaged library.
 */
@Composable
fun BackupPage(app: AppModel, back: (() -> Unit)?) {
  val model = viewModel<BackupModel>()
  val store = app.swirl.backups
  val state by store.state.collectAsStateWithLifecycle()
  val settings by app.settings.state.collectAsStateWithLifecycle()
  val context = LocalContext.current
  val haptics = LocalHaptics.current
  // While a server is shown, its backups: they stay on the server, and only a device that manages it makes, opens or restores them.
  val chosen by app.swirl.remote.chosen.collectAsStateWithLifecycle()
  val isServer = chosen != null
  val mayManage = mayChangeSettings(app)
  val serverName = app.swirl.remote.chosenServer?.name.orEmpty()
  LaunchedEffect(chosen) {
    // The copies in a folder that was chosen are looked at again, and whether the library can be read.
    attempt { store.refresh() }
    model.checkHealth()
  }
  LaunchedEffect(model) { model.felt.collect { if (it) haptics.success() else haptics.failure() } }

  var isBackingUp by remember { mutableStateOf(false) }
  // The password waits while the system's picker asks where the backup goes.
  var password by remember { mutableStateOf<String?>(null) }
  val create = rememberLauncherForActivityResult(ActivityResultContracts.CreateDocument("application/octet-stream")) { uri ->
    if (uri != null) model.backUp(uri, password)
    password = null
  }
  var saving by remember { mutableStateOf<BackupCopy?>(null) }
  val saveCopy = rememberLauncherForActivityResult(ActivityResultContracts.CreateDocument("application/octet-stream")) { uri ->
    val copy = saving
    saving = null
    if (uri != null && copy != null) model.saveCopy(copy, uri)
  }
  val openBackup = rememberLauncherForActivityResult(ActivityResultContracts.OpenDocument()) { uri -> if (uri != null) model.open(uri) }
  val pickApp = rememberLauncherForActivityResult(ActivityResultContracts.OpenDocumentTree()) { tree ->
    if (tree != null) model.moveIn(tree, app.settings.values.categories.categories)
  }
  val pickExport = rememberFolderPicker(app) { path -> if (path != null) model.export(path) }
  val pickCopies = rememberFolderPicker(app) { path -> if (path != null) app.settings.set("backupFolderPath" to path) }
  // A server's files and folders are paths there, typed or chosen from the folders it already works with.
  val openThere = rememberServerPathPicker(app, isFile = true, extra = listOfNotNull(state.folder.ifEmpty { null })) { model.openThere(it) }
  val moveInThere = rememberServerPathPicker(app) { model.moveInThere(it, app.settings.values.categories.categories) }
  val exportThere = rememberServerPathPicker(app) { model.export(it) }
  val copiesThere = rememberServerPathPicker(app, extra = listOfNotNull(state.folder.ifEmpty { null })) { app.settings.set("backupFolderPath" to it) }
  var isRepairing by remember { mutableStateOf(false) }
  var isSettingPassword by remember { mutableStateOf(false) }
  val isBusy = state.work != null || model.isCopying
  val canWork = !isBusy && mayManage
  // Whose backups these are, and that a server's stay on it. Worked out here, since the list's own builder isn't composable.
  val whose = whoseSettingsWords(app, mayManage)?.let { words -> if (isServer) words + " " + stringResource(R.string.remote_backups_note, serverName) else words }

  ListPage(stringResource(R.string.backup_moving), back) {
    serverSettingsNote(whose)
    if (isBusy) item { WorkGroup(state.work, model.isCopying, mayManage) { store.cancel() } }
    item {
      Group(Modifier.readable(), stringResource(R.string.backup_section), stringResource(R.string.backup_note)) {
        row { LinkRow(stringResource(R.string.back_up_now), icon = R.drawable.ic_upload, isEnabled = canWork) { isBackingUp = true } }
      }
    }
    item {
      ServerSettings(app) { Column(Modifier.readable(), Arrangement.spacedBy(8.dp)) {
        Group(title = stringResource(R.string.automatic_copies), footer = stringResource(R.string.automatic_note)) {
          row { SwitchRow(stringResource(R.string.copy_automatically), settings.backsUpAutomatically) { app.settings.set("backsUpAutomatically" to it) } }
          if (settings.backsUpAutomatically) {
            row { StepperRow(stringResource(R.string.copy_interval), settings.backupInterval.coerceIn(1, 30), 1..30) { app.settings.set("backupInterval" to it) } }
            row { StepperRow(stringResource(R.string.copies_kept), settings.backupCopies.coerceIn(1, 50), 1..50) { app.settings.set("backupCopies" to it) } }
          }
          row {
            val folder = settings.backupFolderPath
            val shownFolder = if (folder.isEmpty()) stringResource(R.string.in_swirl) else if (isServer) folder else Folders.title(context, folder)
            LinkRow(stringResource(R.string.copies_folder), shownFolder, R.drawable.ic_folder, isEnabled = mayManage) { if (isServer) copiesThere(folder.ifEmpty { null }) else pickCopies() }
          }
          if (settings.backupFolderPath.isNotEmpty()) row {
            // From afar an empty text is no path, which the server refuses: no folder at all is its own place again.
            if (isServer) LinkRow(stringResource(R.string.use_swirls_own_folder), icon = R.drawable.ic_refresh, isEnabled = mayManage) {
              app.settings.set("backupFolderPath" to null)
            }
            else LinkRow(stringResource(R.string.in_swirl), icon = R.drawable.ic_refresh, isEnabled = mayManage) { app.settings.set("backupFolderPath" to "") }
          }
          row {
            LinkRow(
              stringResource(R.string.copies_password), stringResource(if (state.hasAutomaticPassword) R.string.password_set else R.string.password_not_set), R.drawable.ic_key,
              isEnabled = mayManage,
            ) { isSettingPassword = true }
          }
          row { LinkRow(stringResource(R.string.make_copy_now), icon = R.drawable.ic_archive, isEnabled = canWork) { model.makeCopy() } }
        }
        state.automaticProblem?.let { Note(it, isWarning = true) }
      } }
    }
    if (state.copies.isNotEmpty()) item {
      Group(Modifier.readable(), stringResource(R.string.copies_title)) {
        state.copies.forEach { copy ->
          row {
            Row(
              Format.moment(copy.date), Modifier.clickable(canWork, role = Role.Button) { model.open(copy) }, Format.bytes(copy.size), R.drawable.ic_archive, isEnabled = mayManage,
            ) {
              // A server's copies stay on the server: they never come through the connection.
              if (!isServer) ActionIcon(R.drawable.ic_share, stringResource(R.string.save_to_files)) {
                saving = copy
                saveCopy.launch(File(copy.path).name)
              }
            }
          }
        }
      }
    }
    item {
      Group(Modifier.readable(), stringResource(R.string.restore_word), stringResource(R.string.restore_note)) {
        row { LinkRow(stringResource(R.string.restore_backup), icon = R.drawable.ic_download, isEnabled = canWork) { if (isServer) openThere(state.folder.ifEmpty { null }) else openBackup.launch(arrayOf("*/*")) } }
      }
    }
    item {
      Group(Modifier.readable(), stringResource(R.string.move_in_section), stringResource(R.string.move_in_note)) {
        row { LinkRow(stringResource(R.string.move_in), icon = R.drawable.ic_move, isEnabled = canWork) { if (isServer) moveInThere(null) else pickApp.launch(null) } }
      }
    }
    item {
      Group(Modifier.readable(), stringResource(R.string.move_out_section), stringResource(R.string.export_note)) {
        row { LinkRow(stringResource(R.string.export_torrents), icon = R.drawable.ic_file, isEnabled = canWork) { if (isServer) exportThere(settings.downloadFolderPath.ifEmpty { null }) else pickExport() } }
      }
    }
    item {
      Group(Modifier.readable(), stringResource(R.string.repair_section), stringResource(R.string.repair_note)) {
        model.isHealthy?.let { isHealthy ->
          row {
            Row(
              stringResource(if (isHealthy) R.string.library_healthy else R.string.library_damaged), icon = if (isHealthy) R.drawable.ic_check_circle else R.drawable.ic_warning,
              iconColor = if (isHealthy) LocalStatusColors.current.upload else LocalStatusColors.current.warning)
          }
        }
        row { LinkRow(stringResource(R.string.repair_library), icon = R.drawable.ic_wand, isEnabled = canWork) { isRepairing = true } }
      }
    }
  }

  if (isBackingUp) {
    if (isServer) BackUpThereSheet(app, { isBackingUp = false }) { path, chosenPassword ->
      isBackingUp = false
      model.backUpThere(path, chosenPassword)
    } else BackUpSheet({ isBackingUp = false }) { chosenPassword ->
      isBackingUp = false
      password = chosenPassword
      create.launch(BackupFiles.backupName())
    }
  }
  model.restore?.let { RestoreSheet(app, model, it) }
  model.moveIn?.let { MoveInSheet(app, model, it) }
  if (isSettingPassword) {
    val note = if (isServer) stringResource(R.string.remote_copies_password_note, serverName) else stringResource(R.string.copies_password_note)
    CopiesPasswordDialog(state.hasAutomaticPassword, note, { isSettingPassword = false }) {
      isSettingPassword = false
      model.setPassword(it)
    }
  }
  if (isRepairing) RepairDialog(app, isServer, { isRepairing = false }) { folders ->
    isRepairing = false
    model.repair(folders)
  }
  model.outcome?.let { OutcomeDialog(model, it) }
}

/** What's under way, how far it got, and a way to stop it. */
@Composable
private fun WorkGroup(work: BackupWork?, isCopying: Boolean, mayStop: Boolean, cancel: () -> Unit) {
  val words = stringResource(
    when (work?.kind) {
      "backup" -> R.string.work_backup
      "automatic" -> R.string.work_automatic
      "opening" -> R.string.work_opening
      "restore" -> R.string.work_restore
      "scan" -> R.string.work_scan
      "importing" -> R.string.work_importing
      "export" -> R.string.work_export
      "repair" -> R.string.work_repair
      else -> R.string.copying_in
    })
  val fraction = work?.fraction
  Group(Modifier.readable()) {
    row {
      Row(
        words, detail = work?.item, start = { if (fraction == null) LoadingIndicator() },
        below = { if (fraction != null) Bar(fraction, MaterialTheme.colorScheme.primary, Modifier.padding(top = 8.dp), isMoving = true) },
      ) { if (work != null && !isCopying && mayStop) TextButton(cancel) { Text(stringResource(R.string.stop)) } }
    }
  }
}

/** Asks for a password of the backup's own, which is optional, before the system asks where it goes. */
@Composable
private fun BackUpSheet(close: () -> Unit, start: (String?) -> Unit) {
  var first by remember { mutableStateOf("") }
  var second by remember { mutableStateOf("") }
  // Without a password, what was typed into the second field, which is gone then, doesn't count.
  val isSame = first.isEmpty() || first == second
  Sheet(
    stringResource(R.string.backup_sheet_title), close,
    bottom = {
      MainButton(stringResource(R.string.choose_where_to_save), R.drawable.ic_upload, isSame, R.drawable.ic_folder) { start(first.ifEmpty { null }) }
    },
  ) {
    Text(stringResource(R.string.backup_password_note), color = MaterialTheme.colorScheme.onSurfaceVariant, style = MaterialTheme.typography.bodyMedium)
    SecretField(stringResource(R.string.field_password), first, stringResource(R.string.optional), true, false, true, { first = it }) {}
    if (first.isNotEmpty()) SecretField(stringResource(R.string.repeat_password), second, "", true, true, true, { second = it }) { if (isSame) start(first) }
    if (first.isNotEmpty() && second.isNotEmpty() && !isSame) Note(stringResource(R.string.passwords_differ), isWarning = true)
  }
}

/** Sets the password that automatic copies are encrypted with, or forgets it. `note` says where it's kept: here, or on the server. */
@Composable
private fun CopiesPasswordDialog(hasOne: Boolean, note: String, close: () -> Unit, save: (String?) -> Unit) {
  var first by remember { mutableStateOf("") }
  var second by remember { mutableStateOf("") }
  val canSave = first.isNotEmpty() && first == second
  AlertDialog(
    close,
    confirmButton = {
      Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
        TextButton({ save(first) }, enabled = canSave) { Text(stringResource(R.string.save)) }
        if (hasOne) TextButton({ save(null) }) { Text(stringResource(R.string.remove_password), color = MaterialTheme.colorScheme.error) }
        TextButton(close) { Text(stringResource(R.string.cancel)) }
      }
    },
    title = { Text(stringResource(R.string.copies_password)) },
    text = {
      Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
        Text(note)
        SecretField(stringResource(R.string.field_password), first, "", true, false, true, { first = it }) {}
        SecretField(stringResource(R.string.repeat_password), second, "", true, true, true, { second = it }) { if (canSave) save(first) }
        if (second.isNotEmpty() && first != second) Text(stringResource(R.string.passwords_differ), color = LocalStatusColors.current.warning)
      }
    })
}

/** Says clearly what a repair does before it's begun, with a folder of torrent files that it can use as well: on a server, a folder there. */
@Composable
private fun RepairDialog(app: AppModel, isServer: Boolean, close: () -> Unit, repair: (List<String>) -> Unit) {
  val context = LocalContext.current
  val haptics = LocalHaptics.current
  var folder by remember { mutableStateOf<String?>(null) }
  val pickHere = rememberFolderPicker(app) { path -> if (path != null) folder = path }
  val pickThere = rememberServerPathPicker(app) { folder = it }
  val pick = { if (isServer) pickThere(null) else pickHere() }
  // It can't be taken back once it's done.
  LaunchedEffect(Unit) { haptics.warning() }
  AlertDialog(
    close,
    confirmButton = { TextButton({ repair(listOfNotNull(folder)) }) { Text(stringResource(R.string.repair_word), color = MaterialTheme.colorScheme.error) } },
    dismissButton = { TextButton(close) { Text(stringResource(R.string.cancel)) } },
    icon = { Icon(painterResource(R.drawable.ic_warning), null, tint = LocalStatusColors.current.warning) },
    title = { Text(stringResource(R.string.repair_title)) },
    text = {
      Column(verticalArrangement = Arrangement.spacedBy(12.dp)) {
        Text(stringResource(R.string.repair_warning))
        TextButton(pick, Modifier.fillMaxWidth()) { Text(folder?.let { if (isServer) it else Folders.title(context, it) } ?: stringResource(R.string.repair_with_folder)) }
      }
    })
}

/** What came of it, with what can be done next. */
@Composable
private fun OutcomeDialog(model: BackupModel, outcome: Outcome) {
  val context = LocalContext.current
  val close = { model.outcome = null }
  AlertDialog(
    close,
    confirmButton = {
      Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
        if (outcome.offersRestart) TextButton({
          close()
          model.restartEngine()
        }) { Text(stringResource(R.string.restart_now)) }
        outcome.folder?.let { folder ->
          TextButton({
            close()
            Folders.show(context, File(folder))
          }) { Text(stringResource(R.string.show_in_files)) }
        }
        TextButton(close) { Text(stringResource(R.string.ok)) }
      }
    },
    icon = {
      Icon(
        painterResource(if (outcome.isProblem) R.drawable.ic_warning else R.drawable.ic_check_circle), null,
        tint = if (outcome.isProblem) MaterialTheme.colorScheme.error else LocalStatusColors.current.upload)
    },
    title = { Text(outcome.title) },
    text = if (outcome.lines.isEmpty()) null else { { Text(outcome.lines.joinToString("\n")) } })
}
