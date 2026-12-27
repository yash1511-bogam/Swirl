package app.bitrig.swirl.ui.add

import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.material3.Button
import androidx.compose.material3.FilledTonalButton
import androidx.compose.material3.Icon
import androidx.compose.material3.LoadingIndicator
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import app.bitrig.swirl.R
import app.bitrig.swirl.engine.CloudAccount
import app.bitrig.swirl.engine.CloudItem
import app.bitrig.swirl.engine.CloudLocation
import app.bitrig.swirl.feel.LocalHaptics
import app.bitrig.swirl.store.SaveLocation
import app.bitrig.swirl.system.Folders
import app.bitrig.swirl.ui.AppModel
import app.bitrig.swirl.ui.cloud.PathBar
import app.bitrig.swirl.ui.detail.FileNode
import app.bitrig.swirl.ui.parts.Empty
import app.bitrig.swirl.ui.parts.Group
import app.bitrig.swirl.ui.parts.LinkRow
import app.bitrig.swirl.ui.parts.Row
import app.bitrig.swirl.ui.parts.Sheet
import app.bitrig.swirl.ui.parts.TextDialog
import app.bitrig.swirl.ui.parts.logo
import app.bitrig.swirl.ui.shell.rememberFolderPicker
import app.bitrig.swirl.ui.theme.LocalStatusColors
import kotlinx.coroutines.launch

/** "Download › Swirl" or "Backblaze B2 › Films". */
@Composable
fun placeName(app: AppModel, place: SaveLocation): String {
  val cloud by app.swirl.cloud.state.collectAsStateWithLifecycle()
  return when (place) {
    is SaveLocation.Folder -> Folders.title(LocalContext.current, place.path)
    is SaveLocation.Cloud -> {
      val name = cloud.accounts.firstOrNull { it.id == place.location.account }?.name ?: stringResource(R.string.removed_connection)
      if (place.location.path.isEmpty()) name else "$name › ${place.location.path.replace("/", " › ")}"
    }
  }
}

/** Where something is saved, and a sheet to change it. */
@Composable
fun PlaceRow(app: AppModel, place: SaveLocation, title: String = stringResource(R.string.save_to), asksLater: Boolean = false, choose: (SaveLocation) -> Unit) {
  var isOpen by remember { mutableStateOf(false) }
  LinkRow(
    title, if (asksLater) stringResource(R.string.ask_later) else placeName(app, place), if (place is SaveLocation.Cloud) R.drawable.ic_cloud else R.drawable.ic_folder) { isOpen = true }
  if (isOpen) PlaceSheet(app, place, { isOpen = false }) {
    isOpen = false
    choose(it)
  }
}

@Composable
private fun PlaceSheet(app: AppModel, place: SaveLocation, close: () -> Unit, choose: (SaveLocation) -> Unit) {
  val context = LocalContext.current
  val cloud by app.swirl.cloud.state.collectAsStateWithLifecycle()
  val prefs by app.swirl.prefs.state.collectAsStateWithLifecycle()
  var browsing by remember { mutableStateOf<CloudAccount?>(null) }
  val pick = rememberFolderPicker(app) { path -> if (path != null) choose(SaveLocation.Folder(path)) }
  val usual = app.settings.values.downloadFolderPath.ifEmpty { Folders.usual(context).path }
  val folders = (listOf(usual, Folders.usual(context).path) + prefs.folders).distinct()
  val cards = remember { Folders.removable(context) }

  Sheet(stringResource(R.string.save_to), close) {
    Group(title = stringResource(R.string.on_this_device)) {
      folders.forEach { path -> row { Choice(R.drawable.ic_folder, Folders.title(context, path), place == SaveLocation.Folder(path)) { choose(SaveLocation.Folder(path)) } } }
      cards.forEach { card -> row { Choice(R.drawable.ic_sd_card, stringResource(R.string.sd_card), place == SaveLocation.Folder(card.path)) { choose(SaveLocation.Folder(card.path)) } } }
      row { LinkRow(stringResource(R.string.choose_folder), icon = R.drawable.ic_create_folder) { pick() } }
    }
    if (cloud.accounts.isNotEmpty()) Group(title = stringResource(R.string.in_the_cloud), footer = stringResource(R.string.cloud_note)) {
      cloud.accounts.forEach { account -> row { LinkRow(account.name, account.detail, account.provider.logo, iconColor = Color.Unspecified) { browsing = account } } }
    }
  }
  browsing?.let { account ->
    val start = (place as? SaveLocation.Cloud)?.location?.takeIf { it.account == account.id }?.path.orEmpty()
    CloudFolderSheet(app, account, start, { browsing = null }) { path ->
      browsing = null
      choose(SaveLocation.Cloud(CloudLocation(account.id, path)))
    }
  }
}

@Composable
private fun Choice(icon: Int, title: String, isChosen: Boolean, choose: () -> Unit) {
  val haptics = LocalHaptics.current
  Row(title, Modifier.clickable(role = Role.RadioButton) {
    if (!isChosen) haptics.select()
    choose()
  }, icon = icon) {
    if (isChosen) Icon(painterResource(R.drawable.ic_check), stringResource(R.string.on), tint = MaterialTheme.colorScheme.primary)
  }
}

/** Picks a folder in a cloud service, or makes a new one. */
@Composable
fun CloudFolderSheet(app: AppModel, account: CloudAccount, start: String, close: () -> Unit, choose: (String) -> Unit) {
  var path by remember { mutableStateOf(start) }
  var folders by remember { mutableStateOf<List<CloudItem>?>(null) }
  var problem by remember { mutableStateOf<String?>(null) }
  var attempt by remember { mutableIntStateOf(0) }
  var isNaming by remember { mutableStateOf(false) }
  val scope = rememberCoroutineScope()
  LaunchedEffect(path, attempt) {
    folders = null
    problem = null
    runCatching { app.swirl.cloud.list(account.id, path) }
      .onSuccess { found -> folders = found.filter { it.isFolder }.sortedWith { a, b -> FileNode.compare(a.name, b.name) } }
      .onFailure { problem = it.localizedMessage }
  }
  Sheet(
    stringResource(R.string.choose_a_folder), close,
    bottom = {
      Row(horizontalArrangement = Arrangement.spacedBy(12.dp)) {
        FilledTonalButton({ isNaming = true }, Modifier.weight(1f)) { Text(stringResource(R.string.new_folder)) }
        Button({ choose(path) }, Modifier.weight(1f), enabled = problem == null) { Text(stringResource(R.string.save_here)) }
      }
    },
  ) {
    PathBar(account.name, path) { path = it }
    val shown = folders
    val text = problem
    when {
      text != null -> Empty(stringResource(R.string.something_wrong), text, Modifier.fillMaxWidth(), R.drawable.ic_cloud_off) { FilledTonalButton({ attempt++ }) { Text(stringResource(R.string.try_again)) } }
      shown == null -> LoadingIndicator(Modifier.align(Alignment.CenterHorizontally).padding(40.dp).size(56.dp))
      shown.isEmpty() -> Empty(stringResource(R.string.no_folders), stringResource(R.string.no_folders_detail), Modifier.fillMaxWidth(), R.drawable.ic_folder)
      else -> Group { shown.forEach { item -> row { LinkRow(item.name, icon = R.drawable.ic_folder) { path = item.path } } } }
    }
  }
  if (isNaming) TextDialog(stringResource(R.string.new_folder), "", stringResource(R.string.name), stringResource(R.string.create), { isNaming = false }) { name ->
    isNaming = false
    scope.launch {
      val new = if (path.isEmpty()) name else "$path/$name"
      runCatching { app.swirl.cloud.createFolder(account.id, new) }.onSuccess { path = new }.onFailure { problem = it.localizedMessage }
    }
  }
}

/** A problem, or something to know, right where it matters. */
@Composable
fun Note(text: String, modifier: Modifier = Modifier, isProblem: Boolean = false, isWarning: Boolean = false) {
  val status = LocalStatusColors.current
  val color = if (isProblem) status.error else if (isWarning) status.warning else MaterialTheme.colorScheme.onSurfaceVariant
  Row(modifier.fillMaxWidth().padding(horizontal = 12.dp), Arrangement.spacedBy(12.dp)) {
    Icon(painterResource(if (isProblem) R.drawable.ic_error else if (isWarning) R.drawable.ic_warning else R.drawable.ic_info), null, Modifier.size(20.dp), color)
    Text(text, color = color, style = MaterialTheme.typography.bodyMedium)
  }
}
