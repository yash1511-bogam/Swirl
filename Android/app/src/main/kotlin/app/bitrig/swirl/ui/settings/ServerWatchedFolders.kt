package app.bitrig.swirl.ui.settings

import android.text.format.DateUtils
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import app.bitrig.swirl.R
import app.bitrig.swirl.engine.WatchStatus
import app.bitrig.swirl.engine.WatchedFolder
import app.bitrig.swirl.engine.WatchedFolderSettings
import app.bitrig.swirl.engine.WatchedPlace
import app.bitrig.swirl.service.FolderWatch
import app.bitrig.swirl.ui.AppModel
import app.bitrig.swirl.ui.parts.ChoiceRow
import app.bitrig.swirl.ui.parts.Group
import app.bitrig.swirl.ui.parts.InfoRow
import app.bitrig.swirl.ui.parts.LinkRow
import app.bitrig.swirl.ui.parts.SwitchRow
import app.bitrig.swirl.ui.parts.readable
import app.bitrig.swirl.ui.remote.rememberServerPathPicker
import app.bitrig.swirl.ui.remote.serverPathName
import java.util.UUID

/** What the path picker gives a path for, while it's open. */
private sealed interface ServerPicking {
  data object NewFolder : ServerPicking
  data class Again(val id: String) : ServerPicking
  data class Target(val id: String) : ServerPicking
}

/** The server's watched folders as one change of its settings, which it checks: every path in them has to be in a folder it allows. */
internal object ServerWatching {
  /** A new folder at a path on the server, or nothing for one it watches already or when there are as many as it keeps. */
  fun adding(settings: WatchedFolderSettings, path: String, id: String = UUID.randomUUID().toString().uppercase()): WatchedFolderSettings? {
    val clean = path.trim().trimEnd('/').ifEmpty { "/" }
    if (settings.folders.size >= WatchedFolderSettings.MAXIMUM || settings.folders.any { it.path?.trimEnd('/') == clean }) return null
    return settings.copy(folders = settings.folders + WatchedFolder(id, serverPathName(clean), path = clean))
  }

  /** The folder at another path, such as after it moved there; the Mac's bookmark of the old one goes, since it names that one. */
  fun moving(folder: WatchedFolder, path: String): WatchedFolder = path.trim().trimEnd('/').ifEmpty { "/" }.let { folder.copy(path = it, name = serverPathName(it), bookmark = null) }

  /** Where "move" puts what was added: a folder on the server. */
  fun target(folder: WatchedFolder, path: String): WatchedFolder = path.trim().trimEnd('/').ifEmpty { "/" }.let { folder.copy(moveTo = WatchedPlace(serverPathName(it), path = it)) }

  /** The folders a server has: they have a path there. A folder of Android's own picker, from a backup made on a phone, isn't one of them. */
  fun shown(settings: WatchedFolderSettings): List<WatchedFolder> = settings.folders.filter { !it.path.isNullOrEmpty() }
}

/**
 * The watched folders of the server that's shown: folders on the server, typed or chosen from those it already works with, each with
 * its category, subfolders, paused and what happens to the files afterwards. The server looks into them by itself.
 */
@Composable
internal fun ServerWatchedFolderGroups(app: AppModel) {
  val settings by app.settings.state.collectAsStateWithLifecycle()
  // While a server is shown, what its folders did comes from it (EngineSwitch.SHOWN).
  val state by FolderWatch.state.collectAsStateWithLifecycle()
  val mayChange = mayChangeSettings(app)
  val watched = settings.watchedFolders
  val folders = ServerWatching.shown(watched)
  val categories = settings.categories.categories
  var picking by remember { mutableStateOf<ServerPicking?>(null) }
  fun change(id: String, edit: (WatchedFolder) -> WatchedFolder) {
    val now = app.settings.values.watchedFolders
    app.settings.setWatchedFolders(now.copy(folders = now.folders.map { if (it.id == id) edit(it) else it }))
  }
  val pick = rememberServerPathPicker(app) { path ->
    val purpose = picking
    picking = null
    val now = app.settings.values.watchedFolders
    when (purpose) {
      ServerPicking.NewFolder -> ServerWatching.adding(now, path)?.let { app.settings.setWatchedFolders(it) }
      is ServerPicking.Again -> change(purpose.id) { ServerWatching.moving(it, path) }
      is ServerPicking.Target -> change(purpose.id) { ServerWatching.target(it, path) }
      null -> Unit
    }
  }
  fun launch(purpose: ServerPicking, start: String?) {
    picking = purpose
    pick(start)
  }
  ServerSettings(app) {
    Column(Modifier.readable(), verticalArrangement = Arrangement.spacedBy(16.dp)) {
      Group(title = stringResource(R.string.watched_folders), footer = stringResource(R.string.remote_watched_note, app.swirl.remote.chosenServer?.name.orEmpty(), state.notAddedFolder)) {
        row {
          LinkRow(stringResource(R.string.add_folder), icon = R.drawable.ic_add, isEnabled = mayChange && watched.folders.size < WatchedFolderSettings.MAXIMUM) {
            launch(ServerPicking.NewFolder, settings.downloadFolderPath.ifBlank { null })
          }
        }
      }
      for (folder in folders) {
        val status = state.folders[folder.id]
        Group(title = folder.name.ifBlank { folder.path.orEmpty() }, footer = listOfNotNull(folder.path, stringResource(afterwardsNoteOf(folder.afterwards))).joinToString("\n")) {
          row { SwitchRow(stringResource(R.string.watch_folder), folder.isEnabled, detail = serverSummary(folder, status)) { on -> change(folder.id) { it.copy(isEnabled = on) } } }
          if (status?.problem != null) row { LinkRow(stringResource(R.string.choose_again), icon = R.drawable.ic_folder, isEnabled = mayChange) { launch(ServerPicking.Again(folder.id), folder.path) } }
          row { SwitchRow(stringResource(R.string.include_subfolders), folder.includesSubfolders) { on -> change(folder.id) { it.copy(includesSubfolders = on) } } }
          row {
            ChoiceRow(
              stringResource(R.string.watch_category), listOf<String?>(null) + categories.map { it.id }, folder.category,
              { id -> categories.firstOrNull { it.id == id }?.name ?: stringResource(R.string.chosen_by_rules) },
            ) { id -> change(folder.id) { it.copy(category = id) } }
          }
          row { SwitchRow(stringResource(R.string.add_paused), folder.addsPaused) { on -> change(folder.id) { it.copy(addsPaused = on) } } }
          row {
            ChoiceRow(stringResource(R.string.afterwards), WatchedFolder.actions, folder.afterwards, { stringResource(actionNameOf(it)) }) { action ->
              change(folder.id) { it.copy(afterwards = action) }
            }
          }
          if (folder.afterwards == "move") {
            row {
              ChoiceRow(
                stringResource(R.string.move_to), listOf(false, true), folder.moveTo != null,
                { isOther -> if (isOther) folder.moveTo?.path ?: folder.moveTo?.name ?: stringResource(R.string.choose) else stringResource(R.string.inside_folder, state.addedFolder) },
              ) { isOther -> if (isOther) launch(ServerPicking.Target(folder.id), folder.moveTo?.path ?: folder.path) else change(folder.id) { it.copy(moveTo = null) } }
            }
          }
          status?.setAside?.forEach { aside -> row { InfoRow(aside.name, aside.reason, icon = R.drawable.ic_warning) } }
          row {
            LinkRow(stringResource(R.string.stop_watching), icon = R.drawable.ic_delete, isEnabled = mayChange) {
              val now = app.settings.values.watchedFolders
              app.settings.setWatchedFolders(now.copy(folders = now.folders.filter { it.id != folder.id }))
            }
          }
        }
      }
    }
  }
}

/** What a folder on the server did last, for its row. */
@Composable
private fun serverSummary(folder: WatchedFolder, status: WatchStatus?): String {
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

private fun actionNameOf(action: String) = when (action) {
  "delete" -> R.string.delete_file
  "move" -> R.string.move_file
  else -> R.string.leave_file
}

private fun afterwardsNoteOf(action: String) = when (action) {
  "delete" -> R.string.delete_file_note
  "move" -> R.string.move_file_note
  else -> R.string.leave_file_note
}
