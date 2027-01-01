package app.bitrig.swirl.ui.settings

import android.content.Context
import android.content.Intent
import android.net.Uri
import android.provider.DocumentsContract
import android.text.format.DateUtils
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.lazy.LazyListScope
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.unit.dp
import androidx.core.net.toUri
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import app.bitrig.swirl.R
import app.bitrig.swirl.engine.EngineClient
import app.bitrig.swirl.engine.WatchStatus
import app.bitrig.swirl.engine.WatchedFolder
import app.bitrig.swirl.engine.WatchedFolderSettings
import app.bitrig.swirl.engine.WatchedPlace
import app.bitrig.swirl.service.FolderWatch
import app.bitrig.swirl.store.SettingsStore
import app.bitrig.swirl.system.attempt
import app.bitrig.swirl.ui.AppModel
import app.bitrig.swirl.ui.parts.ChoiceRow
import app.bitrig.swirl.ui.parts.Group
import app.bitrig.swirl.ui.parts.InfoRow
import app.bitrig.swirl.ui.parts.LinkRow
import app.bitrig.swirl.ui.parts.SwitchRow
import app.bitrig.swirl.ui.parts.readable
import java.util.UUID

/** Watched folders on the Downloads page: Swirl adds the torrent files and magnet links that appear in them. */
fun LazyListScope.watchedFolderItems(app: AppModel) {
  item { WatchedFolderGroups(app) }
}

/** Keeps the folders, as the engine does. */
fun SettingsStore.setWatchedFolders(settings: WatchedFolderSettings) =
  set("watchedFolders" to EngineClient.json.encodeToJsonElement(WatchedFolderSettings.serializer(), settings))

/** What the picker gives for, while it's open. */
private sealed interface Picking {
  data object NewFolder : Picking
  data class Again(val id: String) : Picking
  data class Target(val id: String) : Picking
}

@Composable
private fun WatchedFolderGroups(app: AppModel) {
  // A server's folders are paths there, which this phone types or chooses from its places.
  if (isServerShown(app)) return ServerWatchedFolderGroups(app)
  val settings by app.settings.state.collectAsStateWithLifecycle()
  val state by FolderWatch.state.collectAsStateWithLifecycle()
  val context = LocalContext.current
  val folders = settings.watchedFolders.folders.filter { !it.tree.isNullOrEmpty() }
  val categories = settings.categories.categories
  var picking by remember { mutableStateOf<Picking?>(null) }
  fun change(id: String, edit: (WatchedFolder) -> WatchedFolder) {
    val watched = app.settings.values.watchedFolders
    app.settings.setWatchedFolders(watched.copy(folders = watched.folders.map { if (it.id == id) edit(it) else it }))
  }
  val pick = rememberLauncherForActivityResult(ActivityResultContracts.OpenDocumentTree()) { tree: Uri? ->
    val purpose = picking
    picking = null
    if (tree == null || purpose == null) return@rememberLauncherForActivityResult
    keep(context, tree)
    val name = folderName(context, tree)
    val watched = app.settings.values.watchedFolders
    when (purpose) {
      Picking.NewFolder -> if (watched.folders.none { it.tree == tree.toString() } && watched.folders.size < WatchedFolderSettings.MAXIMUM) {
        app.settings.setWatchedFolders(watched.copy(folders = watched.folders + WatchedFolder(UUID.randomUUID().toString().uppercase(), name, tree = tree.toString())))
        FolderWatch.lookNow()
      }
      is Picking.Again -> change(purpose.id) { it.copy(tree = tree.toString(), name = name) }
      is Picking.Target -> change(purpose.id) { it.copy(moveTo = WatchedPlace(name, tree = tree.toString())) }
    }
  }
  fun launch(purpose: Picking) {
    picking = purpose
    pick.launch(null)
  }
  Column(Modifier.readable(), verticalArrangement = Arrangement.spacedBy(16.dp)) {
    Group(title = stringResource(R.string.watched_folders), footer = stringResource(R.string.watched_folders_note, state.notAddedFolder)) {
      row {
        LinkRow(stringResource(R.string.add_folder), icon = R.drawable.ic_add, isEnabled = settings.watchedFolders.folders.size < WatchedFolderSettings.MAXIMUM) {
          launch(Picking.NewFolder)
        }
      }
      if (folders.any { it.isEnabled }) row { LinkRow(stringResource(R.string.look_now), icon = R.drawable.ic_refresh) { FolderWatch.lookNow() } }
    }
    for (folder in folders) {
      val status = state.folders[folder.id]
      Group(title = folder.name, footer = stringResource(afterwardsNote(folder.afterwards))) {
        row { SwitchRow(stringResource(R.string.watch_folder), folder.isEnabled, detail = summary(folder, status)) { on -> change(folder.id) { it.copy(isEnabled = on) } } }
        if (status?.problem != null) row { LinkRow(stringResource(R.string.choose_again), icon = R.drawable.ic_folder) { launch(Picking.Again(folder.id)) } }
        row { SwitchRow(stringResource(R.string.include_subfolders), folder.includesSubfolders) { on -> change(folder.id) { it.copy(includesSubfolders = on) } } }
        row {
          ChoiceRow(
            stringResource(R.string.watch_category), listOf<String?>(null) + categories.map { it.id }, folder.category,
            { id -> categories.firstOrNull { it.id == id }?.name ?: stringResource(R.string.chosen_by_rules) },
          ) { id -> change(folder.id) { it.copy(category = id) } }
        }
        row { SwitchRow(stringResource(R.string.add_paused), folder.addsPaused) { on -> change(folder.id) { it.copy(addsPaused = on) } } }
        row {
          ChoiceRow(stringResource(R.string.afterwards), WatchedFolder.actions, folder.afterwards, { stringResource(actionName(it)) }) { action ->
            change(folder.id) { it.copy(afterwards = action) }
          }
        }
        if (folder.afterwards == "move") {
          row {
            ChoiceRow(
              stringResource(R.string.move_to), listOf(false, true), folder.moveTo != null,
              { isOther -> if (isOther) folder.moveTo?.name ?: stringResource(R.string.choose) else stringResource(R.string.inside_folder, state.addedFolder) },
            ) { isOther -> if (isOther) launch(Picking.Target(folder.id)) else change(folder.id) { it.copy(moveTo = null) } }
          }
        }
        status?.setAside?.forEach { aside -> row { InfoRow(aside.name, aside.reason, icon = R.drawable.ic_warning) } }
        row {
          LinkRow(stringResource(R.string.stop_watching), icon = R.drawable.ic_delete) {
            val watched = app.settings.values.watchedFolders
            app.settings.setWatchedFolders(watched.copy(folders = watched.folders.filter { it.id != folder.id }))
            folder.tree?.let { tree -> release(context, tree.toUri(), app) }
          }
        }
      }
    }
  }
}

/** What a folder did last, for its row. */
@Composable
private fun summary(folder: WatchedFolder, status: WatchStatus?): String {
  if (!folder.isEnabled) return stringResource(R.string.off)
  status?.problem?.let { return it }
  val parts = mutableListOf<String>()
  if (status != null && status.added > 0) parts += stringResource(R.string.watch_added, status.added)
  if (status != null && status.waiting > 0) parts += stringResource(R.string.watch_waiting, status.waiting)
  val looked = status?.lastLook
  parts += if (looked == null) stringResource(R.string.watch_not_yet) else stringResource(
    R.string.watch_looked, DateUtils.getRelativeTimeSpanString((looked * 1000).toLong(), System.currentTimeMillis(), DateUtils.MINUTE_IN_MILLIS).toString())
  return parts.joinToString(" · ")
}

private fun actionName(action: String) = when (action) {
  "delete" -> R.string.delete_file
  "move" -> R.string.move_file
  else -> R.string.leave_file
}

private fun afterwardsNote(action: String) = when (action) {
  "delete" -> R.string.delete_file_note
  "move" -> R.string.move_file_note
  else -> R.string.leave_file_note
}

/** Keeps the permission for a picked folder across restarts. Some providers only let it be read. */
private fun keep(context: Context, tree: Uri) {
  val resolver = context.contentResolver
  try {
    resolver.takePersistableUriPermission(tree, Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_GRANT_WRITE_URI_PERMISSION)
  } catch (_: SecurityException) {
    attempt { resolver.takePersistableUriPermission(tree, Intent.FLAG_GRANT_READ_URI_PERMISSION) }
  }
}

/** Gives a folder's permission back once nothing uses it any more. */
private fun release(context: Context, tree: Uri, app: AppModel) {
  val watched = app.settings.values.watchedFolders.folders
  if (watched.any { it.tree == tree.toString() || it.moveTo?.tree == tree.toString() }) return
  attempt { context.contentResolver.releasePersistableUriPermission(tree, Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_GRANT_WRITE_URI_PERMISSION) }
}

/** The folder's own name, as its provider says it. */
private fun folderName(context: Context, tree: Uri): String {
  val document = DocumentsContract.buildDocumentUriUsingTree(tree, DocumentsContract.getTreeDocumentId(tree))
  val name = runCatching {
    context.contentResolver.query(document, arrayOf(DocumentsContract.Document.COLUMN_DISPLAY_NAME), null, null, null)?.use { if (it.moveToFirst()) it.getString(0) else null }
  }.getOrNull()
  return name ?: DocumentsContract.getTreeDocumentId(tree).substringAfterLast(':').substringAfterLast('/').ifEmpty { tree.toString() }
}
