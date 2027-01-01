package app.bitrig.swirl.ui.backup

import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import app.bitrig.swirl.R
import app.bitrig.swirl.engine.BackupPreview
import app.bitrig.swirl.engine.CloudState
import app.bitrig.swirl.engine.EngineClient
import app.bitrig.swirl.engine.ImportPreviewItem
import app.bitrig.swirl.system.Folders
import app.bitrig.swirl.system.Format
import app.bitrig.swirl.ui.AppModel
import app.bitrig.swirl.ui.add.MainButton
import app.bitrig.swirl.ui.add.Note
import app.bitrig.swirl.ui.cloud.SecretField
import app.bitrig.swirl.ui.parts.ChoiceRow
import app.bitrig.swirl.ui.parts.Group
import app.bitrig.swirl.ui.parts.GroupScope
import app.bitrig.swirl.ui.parts.LinkRow
import app.bitrig.swirl.ui.parts.LoadingIndicator
import app.bitrig.swirl.ui.parts.Row
import app.bitrig.swirl.ui.parts.Sheet
import app.bitrig.swirl.ui.parts.SwitchRow
import app.bitrig.swirl.ui.remote.rememberServerPathPicker
import app.bitrig.swirl.ui.shell.rememberFolderPicker
import app.bitrig.swirl.ui.theme.LocalStatusColors

/** What the folder picker is choosing for: one of the other device's folders, or the one for everything else. */
private const val EVERYTHING_ELSE = "\u0000"

/** The apps Swirl can move in from, as the engine names them, with their own names. */
private val clients = listOf("qBittorrent" to "qBittorrent", "transmission" to "Transmission", "deluge" to "Deluge", "uTorrent" to "µTorrent")

private fun clientName(client: String) = clients.firstOrNull { it.first.equals(client, ignoreCase = true) }?.second ?: client

/** How many of what are listed at most. The numbers above them count all. */
private const val LISTED = 30

/** Where the other device's folders are here, each chosen with the system's picker, or on a server typed there. */
private fun GroupScope.folderRows(folders: List<String>, mapped: Map<String, String>, fallback: String?, usual: String, isServer: Boolean, choose: (String) -> Unit) {
  folders.forEach { from ->
    row {
      val context = LocalContext.current
      LinkRow(from, mapped[from]?.takeIf { it.isNotEmpty() }?.let { if (isServer) it else Folders.title(context, it) } ?: stringResource(R.string.choose), R.drawable.ic_folder) { choose(from) }
    }
  }
  row {
    val context = LocalContext.current
    val place = fallback ?: usual
    LinkRow(stringResource(R.string.everything_else), if (isServer) place.ifEmpty { stringResource(R.string.choose) } else Folders.title(context, place), R.drawable.ic_folder) { choose(EVERYTHING_ELSE) }
  }
}

/** Opening a backup, its password, what it has, and what of it comes back where. */
@Composable
internal fun RestoreSheet(app: AppModel, model: BackupModel, draft: RestoreDraft) {
  val cloud by app.swirl.cloud.state.collectAsStateWithLifecycle()
  val server by app.swirl.remote.chosen.collectAsStateWithLifecycle()
  // A server's restore is the server's, with its connections, which the screens have. One of this phone's own, begun before a server
  // was shown, has this phone's, which its engine sent last.
  val accounts = if (server == null || draft.isOnServer) cloud.usable else remember(server) {
    app.swirl.remote.localState("cloud")?.let { runCatching { EngineClient.json.decodeFromString(CloudState.serializer(), it) }.getOrNull() }?.usable.orEmpty()
  }
  var password by remember { mutableStateOf("") }
  var mappingFor by remember { mutableStateOf<String?>(null) }
  var confirms by remember { mutableStateOf(false) }
  fun mapped(path: String?) {
    val from = mappingFor
    mappingFor = null
    val now = model.restore
    if (path != null && from != null && now != null) model.change(if (from == EVERYTHING_ELSE) now.copy(fallback = path) else now.copy(folders = now.folders + (from to path)))
  }
  val pickHere = rememberFolderPicker(app) { mapped(it) }
  val pickThere = rememberServerPathPicker(app) { mapped(it) }
  val preview = draft.preview
  val hasAny = draft.transfers || (preview?.hasSettings == true && draft.settings) || draft.feeds || draft.connections
  val serverName = app.swirl.remote.chosenServer?.name.orEmpty()
  Sheet(
    stringResource(R.string.restore_word), model::cancelRestore,
    bottom = if (preview == null) null else {
      {
        MainButton(stringResource(R.string.restore_word), R.drawable.ic_download, !draft.isWorking && hasAny, R.drawable.ic_arrow_down, detail = transfersWords(draft, preview)) {
          // What a restore changes on a server is said first, plainly.
          if (draft.isOnServer) {
            confirms = true
          } else {
            model.runRestore()
          }
        }
      }
    },
  ) {
    when {
      draft.needsPassword -> {
        Text(stringResource(R.string.backup_needs_password), style = MaterialTheme.typography.bodyLarge)
        SecretField(stringResource(R.string.field_password), password, "", !draft.isWorking, true, true, { password = it }) { if (password.isNotEmpty()) model.unlock(password) }
        if (draft.isWrongPassword) Note(stringResource(R.string.wrong_backup_password), isProblem = true)
        MainButton(stringResource(R.string.open), R.drawable.ic_lock_open, password.isNotEmpty() && !draft.isWorking) { model.unlock(password) }
      }
      preview == null -> Box(Modifier.fillMaxWidth().padding(40.dp), Alignment.Center) { LoadingIndicator() }
      else -> {
        val about = preview.about
        Group {
          row {
            Row(
              stringResource(R.string.backup_from, about.system, Format.moment(about.created)), icon = R.drawable.ic_archive,
              detail = listOfNotNull(about.appVersion?.let { stringResource(R.string.backup_version, it) }, stringResource(R.string.backup_encrypted).takeIf { about.isEncrypted })
                .joinToString(" · "))
          }
        }
        Group(title = stringResource(R.string.restore_what)) {
          row {
            SwitchRow(stringResource(R.string.transfers), draft.transfers, stringResource(R.string.category_count, preview.transfers.size)) { model.change(draft.copy(transfers = it)) }
          }
          if (preview.hasSettings) row {
            SwitchRow(stringResource(R.string.restore_settings), draft.settings, stringResource(R.string.count_categories, preview.categoryCount)) { model.change(draft.copy(settings = it)) }
          }
          if (preview.feedCount > 0 || preview.ruleCount > 0) row {
            SwitchRow(
              stringResource(R.string.restore_feeds), draft.feeds,
              stringResource(R.string.count_feeds, preview.feedCount) + " · " + stringResource(R.string.count_rules, preview.ruleCount)) { model.change(draft.copy(feeds = it)) }
          }
          if (preview.connections.isNotEmpty()) row {
            SwitchRow(stringResource(R.string.restore_connections_switch), draft.connections, preview.connections.joinToString(", ") { it.name }) {
              model.change(draft.copy(connections = it))
            }
          }
        }
        if (draft.transfers) Group(title = stringResource(R.string.restore_folders), footer = stringResource(R.string.restore_folders_note)) {
          val usual = if (draft.isOnServer) app.settings.values.downloadFolderPath else app.settings.values.downloadFolderPath.ifEmpty { Folders.usual(app.localized).path }
          folderRows(preview.folders, draft.folders, draft.fallback, usual, draft.isOnServer) { from ->
            mappingFor = from
            if (draft.isOnServer) pickThere(draft.folders[from]) else pickHere()
          }
        }
        AccountChoices(model, draft, preview, accounts.map { it.id to it.name })
        Group(footer = stringResource(R.string.replaces_note)) {
          row { SwitchRow(stringResource(R.string.replaces_existing), draft.replaces) { model.change(draft.copy(replaces = it)) } }
          row { CheckRow(draft.checksFully) { model.change(draft.copy(checksFully = it)) } }
        }
      }
    }
  }
  if (confirms) RestoreThereDialog(serverName, { confirms = false }) { model.runRestore() }
}

@Composable
private fun transfersWords(draft: RestoreDraft, preview: BackupPreview) = if (draft.transfers) stringResource(R.string.category_count, preview.transfers.size) else null

/** The backup's cloud connections that aren't here: one of the connections here, or this device instead. */
@Composable
private fun AccountChoices(model: BackupModel, draft: RestoreDraft, preview: BackupPreview, here: List<Pair<String, String>>) {
  val asked = preview.accounts.filter { !it.isHere && !(it.comesAlong && draft.connections) }
  if (asked.isEmpty() || !draft.transfers) return
  Group(title = stringResource(R.string.cloud_connections)) {
    asked.forEach { account ->
      row {
        ChoiceRow(
          account.name ?: account.provider?.title ?: account.id, listOf("") + here.map { it.first }, draft.accounts[account.id] ?: "",
          { id -> if (id.isEmpty()) stringResource(R.string.save_on_device) else here.firstOrNull { it.first == id }?.second.orEmpty() }, icon = R.drawable.ic_cloud,
        ) { model.change(draft.copy(accounts = draft.accounts + (account.id to it))) }
      }
    }
  }
}

/** Quickly, or reading every file in full. */
@Composable
private fun CheckRow(isFull: Boolean, change: (Boolean) -> Unit) =
  ChoiceRow(stringResource(R.string.check_files), listOf(false, true), isFull, { stringResource(if (it) R.string.check_full else R.string.check_quick) }, icon = R.drawable.ic_verify, choose = change)

/** Another app's transfers: which app it is, what would come in, and where it goes. */
@Composable
internal fun MoveInSheet(app: AppModel, model: BackupModel, draft: MoveInDraft) {
  // The categories of the device that's shown, which moving in adds to: a server's while one is.
  val categories = app.settings.state.collectAsStateWithLifecycle().value.categories.categories
  val isServer = draft.serverFolder != null
  var mappingFor by remember { mutableStateOf<String?>(null) }
  fun mapped(path: String?) {
    val from = mappingFor
    mappingFor = null
    val now = model.moveIn
    if (path != null && from != null && now != null) model.change(if (from == EVERYTHING_ELSE) now.copy(fallback = path) else now.copy(folders = now.folders + (from to path)))
  }
  val pickHere = rememberFolderPicker(app) { mapped(it) }
  val pickThere = rememberServerPathPicker(app) { mapped(it) }
  val scan = draft.scan
  val items = draft.items
  val coming = items?.count { !it.isAlreadyHere } ?: 0
  Sheet(
    stringResource(R.string.move_in_word), model::cancelMoveIn,
    bottom = if (scan == null) null else {
      {
        MainButton(
          stringResource(R.string.move_in_word), R.drawable.ic_download, !draft.isWorking && items != null && coming > 0, R.drawable.ic_arrow_down,
          detail = stringResource(R.string.moving_new, coming)) { model.runMoveIn() }
      }
    },
  ) {
    when {
      draft.needsClient -> {
        Text(stringResource(R.string.which_app_note), color = MaterialTheme.colorScheme.onSurfaceVariant, style = MaterialTheme.typography.bodyMedium)
        Group(title = stringResource(R.string.which_app)) {
          clients.forEach { (id, name) -> row { LinkRow(name, icon = R.drawable.ic_apps, isEnabled = !draft.isWorking) { model.scan(id, categories) } } }
        }
      }
      scan == null -> Box(Modifier.fillMaxWidth().padding(40.dp), Alignment.Center) { LoadingIndicator() }
      else -> {
        Group { row { Row(clientName(scan.client), detail = stringResource(R.string.category_count, scan.transfers.size), icon = R.drawable.ic_move) } }
        scan.problems.take(LISTED).forEach { Note(it, isWarning = true) }
        Group(title = stringResource(R.string.rule_preview)) {
          if (items == null) row { Row(stringResource(R.string.looking_through), start = { LoadingIndicator() }) }
          else {
            row {
              val here = items.count { it.isAlreadyHere }
              val found = items.count { it.filesFound }
              Row(
                stringResource(R.string.moving_new, coming), icon = R.drawable.ic_add,
                detail = listOf(stringResource(R.string.restore_already, here), stringResource(R.string.files_found, found)).joinToString(" · "))
            }
            items.take(LISTED).forEach { item -> row { ItemRow(item) } }
          }
        }
        if (scan.folders.isNotEmpty()) Group(title = stringResource(R.string.restore_folders), footer = stringResource(R.string.restore_folders_note)) {
          val usual = if (isServer) app.settings.values.downloadFolderPath else app.settings.values.downloadFolderPath.ifEmpty { Folders.usual(app.localized).path }
          folderRows(scan.folders, draft.folders, draft.fallback, usual, isServer) { from ->
            mappingFor = from
            if (isServer) pickThere(draft.folders[from]) else pickHere()
          }
        }
        if (scan.categories.isNotEmpty()) Group(title = stringResource(R.string.its_categories)) {
          scan.categories.forEach { other ->
            row {
              ChoiceRow(
                other.name, listOf(NEW_CATEGORY, "") + categories.map { it.id }, draft.categories[other.name] ?: NEW_CATEGORY,
                { id ->
                  when (id) {
                    NEW_CATEGORY -> stringResource(R.string.new_category)
                    "" -> stringResource(R.string.no_category)
                    else -> categories.firstOrNull { it.id == id }?.name.orEmpty()
                  }
                }, detail = stringResource(R.string.category_count, other.count), icon = R.drawable.ic_folder,
              ) { model.change(draft.copy(categories = draft.categories + (other.name to it))) }
            }
          }
          row { SwitchRow(stringResource(R.string.as_labels), draft.asLabels) { model.change(draft.copy(asLabels = it)) } }
        }
        Group(footer = stringResource(R.string.keeps_states_note)) {
          row { SwitchRow(stringResource(R.string.keeps_states), draft.keepsStates) { model.change(draft.copy(keepsStates = it)) } }
          row { CheckRow(draft.checksFully) { model.change(draft.copy(checksFully = it)) } }
        }
      }
    }
  }
}

/** One of the other app's transfers: whether it's new, and whether its files were found. */
@Composable
private fun ItemRow(item: ImportPreviewItem) {
  val status = LocalStatusColors.current
  val words = listOfNotNull(
    Format.bytes(item.size), Format.percent(item.progress), stringResource(R.string.files_here).takeIf { item.filesFound && !item.isAlreadyHere },
    stringResource(R.string.already_here).takeIf { item.isAlreadyHere }) + item.notes
  Row(
    item.name, detail = words.joinToString(" · "), icon = if (item.isAlreadyHere) R.drawable.ic_check_circle else if (item.filesFound) R.drawable.ic_folder else R.drawable.ic_download,
    iconColor = if (item.isAlreadyHere) MaterialTheme.colorScheme.outline else if (item.filesFound) status.upload else MaterialTheme.colorScheme.primary, isEnabled = !item.isAlreadyHere)
}
