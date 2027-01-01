package app.bitrig.swirl.ui.shell

import android.content.Intent
import android.net.Uri
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.layout.Column
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateListOf
import androidx.compose.runtime.remember
import androidx.compose.ui.Alignment
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.res.pluralStringResource
import androidx.compose.ui.res.stringResource
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.lifecycle.flowWithLifecycle
import app.bitrig.swirl.R
import app.bitrig.swirl.engine.MediaItem
import app.bitrig.swirl.feel.LocalHaptics
import app.bitrig.swirl.store.Problem
import app.bitrig.swirl.system.Folders
import app.bitrig.swirl.system.attempt
import app.bitrig.swirl.ui.AppModel
import app.bitrig.swirl.ui.RemovalRequest
import app.bitrig.swirl.ui.RemovalRights
import app.bitrig.swirl.ui.SheetContent
import app.bitrig.swirl.ui.add.AddFeedSheet
import app.bitrig.swirl.ui.add.AddMagnetSheet
import app.bitrig.swirl.ui.add.AddTorrentSheet
import app.bitrig.swirl.ui.add.CreateTorrentSheet
import app.bitrig.swirl.ui.categories.CategorySheet
import app.bitrig.swirl.ui.categories.EditTransfersSheet
import app.bitrig.swirl.ui.parts.AlertDialog
import app.bitrig.swirl.ui.parts.TextButton
import app.bitrig.swirl.ui.remote.rememberServerFolderPicker
import app.bitrig.swirl.ui.remote.shownRight
import app.bitrig.swirl.ui.theme.isMaterial
import app.bitrig.swirl.ui.settings.UpdateAsker
import app.bitrig.swirl.ui.transfers.ActionsSheet
import app.bitrig.swirl.ui.transfers.FiltersSheet
import app.bitrig.swirl.ui.transfers.LabelsSheet
import app.bitrig.swirl.ui.transfers.OverviewSheet
import app.bitrig.swirl.ui.transfers.SortSheet
import java.io.File

/** Sheets, questions and problems, over whatever is shown. */
@Composable
fun Dialogs(app: AppModel) {
  when (val sheet = app.sheet) {
    null -> Unit
    is SheetContent.Magnet -> AddMagnetSheet(app, sheet.text, app::closeSheet)
    is SheetContent.Torrent -> AddTorrentSheet(app, sheet.torrent, app::closeSheet)
    SheetContent.Create -> CreateTorrentSheet(app, app::closeSheet)
    is SheetContent.Feed -> AddFeedSheet(app, sheet.url, app::closeSheet)
    SheetContent.Overview -> OverviewSheet(app, app::closeSheet)
    SheetContent.Filters -> FiltersSheet(app, app::closeSheet)
    SheetContent.Sort -> SortSheet(app, app::closeSheet)
    is SheetContent.Actions -> ActionsSheet(app, sheet.ids, app::closeSheet)
    is SheetContent.Labels -> LabelsSheet(app, sheet.ids, app::closeSheet)
    is SheetContent.Category -> CategorySheet(app, sheet.ids, app::closeSheet)
    is SheetContent.EditTransfers -> EditTransfersSheet(app, sheet.ids, app::closeSheet)
  }
  app.removal?.let { RemovalDialog(app, it) }
  app.mediaRemoval?.let { MediaRemovalDialog(app, it) }
  FolderAsker(app)
  UpdateAsker()

  val haptics = LocalHaptics.current
  val problems = remember { mutableStateListOf<Problem>() }
  LaunchedEffect(Unit) {
    app.swirl.stores.problems.collect {
      if (it !in problems) problems += it
      haptics.failure()
    }
  }
  val lifecycle = LocalLifecycleOwner.current.lifecycle
  LaunchedEffect(lifecycle) { app.swirl.reveals.flowWithLifecycle(lifecycle).collect { app.reveal(File(it)) } }
  LaunchedEffect(haptics) { app.felt.collect { haptics.play(it) } }
  // Several that end together are felt once: HapticRules sees to that.
  LaunchedEffect(haptics) { app.swirl.completed.collect { haptics.success() } }
  LaunchedEffect(haptics) { app.swirl.failed.collect { haptics.failure() } }
  problems.firstOrNull()?.let { problem ->
    AlertDialog(
      { problems.remove(problem) }, { TextButton({ problems.remove(problem) }) { Text(stringResource(R.string.ok)) } },
      title = { Text(problem.ownTitle ?: stringResource(problem.title ?: R.string.something_wrong)) }, text = { Text(problem.message) },
      icon = { Icon(painterResource(R.drawable.ic_warning), null, tint = MaterialTheme.colorScheme.error) })
  }
}

@Composable
private fun RemovalDialog(app: AppModel, request: RemovalRequest) {
  val isInCloud = app.isInCloud(request.ids)
  val rights = RemovalRights.of(shownRight(app), isInCloud)
  val chosen by app.swirl.remote.chosen.collectAsStateWithLifecycle()
  val reachesCloud = app.reachesCloud(request.ids)
  val haptics = LocalHaptics.current
  // Removing a transfer can be made good again. Its files are gone.
  LaunchedEffect(request) { if (request.deleteData) haptics.warning() }
  val close = { app.removal = null }
  fun remove(deleteData: Boolean, withFiles: Boolean) {
    app.remove(request.ids, deleteData, withFiles)
    close()
  }
  val name = request.ids.singleOrNull()?.let { app.transfers.find(it)?.name }
  val answers = @Composable {
    // An unfinished file in the cloud goes either way: nothing could continue it.
    if (!request.deleteData && rights.canRemove) TextButton({ remove(rights.takesUnfinished, false) }) { Text(stringResource(R.string.remove), color = MaterialTheme.colorScheme.error) }
    if (rights.canDeleteData) TextButton({ remove(true, reachesCloud) }) { Text(stringResource(R.string.remove_and_delete), color = MaterialTheme.colorScheme.error) }
    TextButton(close) { Text(stringResource(R.string.cancel)) }
  }
  AlertDialog(
    close,
    // One under the other: together they're too long for one line in most languages. Swirl's own alert does that by itself.
    confirmButton = { if (isMaterial) Column(horizontalAlignment = Alignment.End) { answers() } else answers() },
    icon = { Icon(painterResource(R.drawable.ic_delete), null, tint = MaterialTheme.colorScheme.error) },
    title = { Text(if (name != null) stringResource(R.string.remove_one_title, name) else pluralStringResource(R.plurals.remove_many_title, request.ids.size, request.ids.size)) },
    text = {
      // A server's files are there, and not on this device.
      if (chosen != null) Text(stringResource(if (request.deleteData) R.string.remove_server_delete else R.string.remove_server_keep, app.swirl.remote.chosenServer?.name.orEmpty()))
      else Text(stringResource(when {
        isInCloud -> if (request.deleteData) R.string.remove_cloud_delete else R.string.remove_cloud
        !request.deleteData -> R.string.remove_keep
        reachesCloud -> R.string.remove_mixed_delete
        else -> R.string.remove_delete
      }))
    })
}

/** Whether a finished download's file goes from the cloud, too, or only its place in the list. */
@Composable
private fun MediaRemovalDialog(app: AppModel, item: MediaItem) {
  val close = { app.mediaRemoval = null }
  val answers = @Composable {
    TextButton({ app.swirl.media.remove(item.id); close() }) { Text(stringResource(R.string.remove_from_list), color = MaterialTheme.colorScheme.error) }
    TextButton({ app.swirl.media.removeWithFile(item.id); close() }) { Text(stringResource(R.string.remove_and_delete), color = MaterialTheme.colorScheme.error) }
    TextButton(close) { Text(stringResource(R.string.cancel)) }
  }
  AlertDialog(
    close, confirmButton = { if (isMaterial) Column(horizontalAlignment = Alignment.End) { answers() } else answers() },
    icon = { Icon(painterResource(R.drawable.ic_delete), null, tint = MaterialTheme.colorScheme.error) },
    title = { Text(stringResource(R.string.remove_one_title, item.title)) }, text = { Text(stringResource(R.string.remove_media_cloud)) })
}

/** Android's own folder picker, for when the person wants to be asked about every download. */
@Composable
private fun FolderAsker(app: AppModel) {
  val pick = rememberFolderPicker(app) { path ->
    app.folderRequest?.invoke(path)
    app.folderRequest = null
  }
  LaunchedEffect(app.folderRequest) { if (app.folderRequest != null) pick() }
}

/**
 * Opens Android's folder picker and gives back a path that the engine can write to, or null. Says why when it can't. With [server], a
 * folder for the server that's shown while one is, which is typed instead (ServerFolders.kt).
 */
@Composable
fun rememberFolderPicker(app: AppModel, server: Boolean = false, picked: (String?) -> Unit): () -> Unit {
  val context = LocalContext.current
  val notAllowed = stringResource(R.string.folder_not_allowed)
  val noPath = stringResource(R.string.folder_no_path)
  val typed = rememberServerFolderPicker(app, picked)
  val launcher = rememberLauncherForActivityResult(ActivityResultContracts.OpenDocumentTree()) { tree: Uri? ->
    if (tree == null) return@rememberLauncherForActivityResult picked(null)
    val folder = Folders.path(tree)
    if (folder == null || !Folders.canWrite(folder)) {
      app.swirl.stores.report(Problem(R.string.downloads_folder, if (folder == null) noPath else notAllowed))
      return@rememberLauncherForActivityResult picked(null)
    }
    attempt { context.contentResolver.takePersistableUriPermission(tree, Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_GRANT_WRITE_URI_PERMISSION) }
    app.swirl.prefs.update { copy(folders = (listOf(folder.path) + folders).distinct().take(6)) }
    picked(folder.path)
  }
  return { if (server && app.swirl.remote.chosen.value != null) typed() else launcher.launch(null) }
}
