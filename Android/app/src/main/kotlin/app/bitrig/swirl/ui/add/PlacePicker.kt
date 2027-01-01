package app.bitrig.swirl.ui.add

import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.material3.Icon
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
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import app.bitrig.swirl.R
import app.bitrig.swirl.engine.CloudAccount
import app.bitrig.swirl.engine.CloudItem
import app.bitrig.swirl.engine.CloudLocation
import app.bitrig.swirl.engine.remote.RemoteRight
import app.bitrig.swirl.feel.LocalHaptics
import app.bitrig.swirl.store.SaveLocation
import app.bitrig.swirl.system.Folders
import app.bitrig.swirl.ui.AppModel
import app.bitrig.swirl.ui.cloud.PathBar
import app.bitrig.swirl.ui.cloud.ProviderIcon
import app.bitrig.swirl.ui.detail.FileNode
import app.bitrig.swirl.ui.parts.Button
import app.bitrig.swirl.ui.parts.Empty
import app.bitrig.swirl.ui.parts.FilledTonalButton
import app.bitrig.swirl.ui.parts.Group
import app.bitrig.swirl.ui.parts.LinkRow
import app.bitrig.swirl.ui.parts.LoadingIndicator
import app.bitrig.swirl.ui.parts.LocalMayChange
import app.bitrig.swirl.ui.parts.Row
import app.bitrig.swirl.ui.parts.Sheet
import app.bitrig.swirl.ui.parts.TextDialog
import app.bitrig.swirl.ui.parts.logo
import app.bitrig.swirl.ui.remote.shownRight
import app.bitrig.swirl.ui.shell.rememberFolderPicker
import app.bitrig.swirl.ui.theme.LocalStatusColors
import app.bitrig.swirl.ui.theme.isMaterial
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

/**
 * Where something is saved, and a sheet to change it. Swirl's own look has a menu instead.
 * @param sides Around the row, and @param hasNote whether it says what's different in the cloud. Both are for Swirl's own look.
 * @param server Whether it's a place of the server that's shown while one is, whose folders are typed rather than picked (ServerFolders.kt).
 */
@Composable
fun PlaceRow(
  app: AppModel, place: SaveLocation, title: String = stringResource(R.string.save_to), asksLater: Boolean = false, sides: Dp = 20.dp, hasNote: Boolean = false,
  server: Boolean = false, choose: (SaveLocation) -> Unit,
) {
  // A server's folders are never asked for on this phone: its own place, or the one chosen here, is taken (AppModel.place).
  val asks = asksLater && serverOf(app, server) == null
  if (!isMaterial) return PlaceMenuRow(app, place, title, asks, sides, hasNote, server, choose)
  var isOpen by remember { mutableStateOf(false) }
  LinkRow(
    title, if (asks) stringResource(R.string.ask_later) else placeName(app, place), if (place is SaveLocation.Cloud) R.drawable.ic_cloud else R.drawable.ic_folder,
    isEnabled = LocalMayChange.current) { isOpen = true }
  if (isOpen) PlaceSheet(app, place, server, { isOpen = false }) {
    isOpen = false
    choose(it)
  }
}

/** The folders to choose from: the usual one, Swirl's own, and those picked before. */
@Composable
private fun folders(app: AppModel): List<String> {
  val prefs by app.swirl.prefs.state.collectAsStateWithLifecycle()
  val own = Folders.usual(LocalContext.current).path
  return (listOf(app.settings.values.downloadFolderPath.ifEmpty { own }, own) + prefs.folders).distinct()
}

/** The name of the server whose folders a place names, or null when they're this phone's. */
@Composable
private fun serverOf(app: AppModel, server: Boolean): String? {
  val chosen by app.swirl.remote.chosen.collectAsStateWithLifecycle()
  if (!server || chosen == null) return null
  return app.swirl.remote.chosenServer?.name?.ifBlank { null } ?: stringResource(R.string.unknown)
}

@Composable
private fun PlaceMenuRow(app: AppModel, place: SaveLocation, title: String, asksLater: Boolean, sides: Dp, hasNote: Boolean, server: Boolean, choose: (SaveLocation) -> Unit) {
  val context = LocalContext.current
  val haptics = LocalHaptics.current
  val cloud by app.swirl.cloud.state.collectAsStateWithLifecycle()
  val account = (place as? SaveLocation.Cloud)?.let { chosen -> cloud.accounts.firstOrNull { it.id == chosen.location.account } }
  var browsing by remember { mutableStateOf<CloudAccount?>(null) }
  val pick = rememberFolderPicker(app, server) { path -> if (path != null) choose(SaveLocation.Folder(path)) }
  // On a server, only its download folder is known here; the others are typed.
  val onServer = serverOf(app, server)
  val own = folders(app)
  val folders = if (onServer == null) own else listOfNotNull(app.settings.values.downloadFolderPath.ifEmpty { null })
  val cards = remember(onServer) { if (onServer == null) Folders.removable(context) else emptyList() }
  // A server's cloud folders are chosen by browsing them there, which needs the right to control (RemoteKit's Rights.swift).
  val mayBrowse = shownRight(app) >= RemoteRight.control
  fun use(new: SaveLocation) {
    if (new != place) haptics.select()
    choose(new)
  }
  Column {
    MenuRow(title, {
      if (account != null) ProviderIcon(account.provider, 22.dp) else Icon(painterResource(if (place is SaveLocation.Cloud) R.drawable.ic_cloud_off else R.drawable.ic_line_folder), null, Modifier.size(22.dp))
      Text(
        if (asksLater) stringResource(R.string.ask_later) else placeName(app, place), Modifier.weight(1f, fill = false), style = MaterialTheme.typography.bodyLarge, maxLines = 1, overflow = TextOverflow.MiddleEllipsis)
    }, sides = sides, color = MaterialTheme.colorScheme.primary) { close ->
      MenuTitle(onServer?.let { stringResource(R.string.remote_on_server, it) } ?: stringResource(R.string.on_this_device))
      folders.forEach { path ->
        MenuItem(R.drawable.ic_line_folder, Folders.title(context, path), !asksLater && place == SaveLocation.Folder(path)) {
          close()
          use(SaveLocation.Folder(path))
        }
      }
      cards.forEach { card ->
        MenuItem(R.drawable.ic_sd_card, stringResource(R.string.sd_card), place == SaveLocation.Folder(card.path)) {
          close()
          use(SaveLocation.Folder(card.path))
        }
      }
      MenuItem(R.drawable.ic_create_folder, stringResource(R.string.choose_folder)) {
        close()
        pick()
      }
      if (cloud.usable.isNotEmpty() && mayBrowse) {
        MenuLine()
        MenuTitle(stringResource(R.string.in_the_cloud))
        cloud.usable.forEach { item ->
          MenuItem(item.provider.logo, item.name + "…", item.id == account?.id, tint = Color.Unspecified) {
            close()
            browsing = item
          }
        }
      }
    }
    if (hasNote && place is SaveLocation.Cloud) Text(
      stringResource(if (account == null) R.string.connection_gone else R.string.cloud_note), Modifier.padding(start = sides, end = sides, bottom = 12.dp),
      if (account == null) LocalStatusColors.current.warning else MaterialTheme.colorScheme.onSurfaceVariant, style = MaterialTheme.typography.bodySmall)
    else if (hasNote && !mayBrowse && cloud.usable.isNotEmpty()) Text(
      stringResource(R.string.remote_cloud_needs_control), Modifier.padding(start = sides, end = sides, bottom = 12.dp), MaterialTheme.colorScheme.onSurfaceVariant,
      style = MaterialTheme.typography.bodySmall)
  }
  browsing?.let { chosen ->
    CloudFolderSheet(app, chosen, (place as? SaveLocation.Cloud)?.location?.takeIf { it.account == chosen.id }?.path.orEmpty(), { browsing = null }) { path ->
      browsing = null
      choose(SaveLocation.Cloud(CloudLocation(chosen.id, path)))
    }
  }
}

@Composable
private fun PlaceSheet(app: AppModel, place: SaveLocation, server: Boolean, close: () -> Unit, choose: (SaveLocation) -> Unit) {
  val context = LocalContext.current
  val cloud by app.swirl.cloud.state.collectAsStateWithLifecycle()
  var browsing by remember { mutableStateOf<CloudAccount?>(null) }
  val pick = rememberFolderPicker(app, server) { path -> if (path != null) choose(SaveLocation.Folder(path)) }
  // On a server, only its download folder is known here; the others are typed.
  val onServer = serverOf(app, server)
  val own = folders(app)
  val folders = if (onServer == null) own else listOfNotNull(app.settings.values.downloadFolderPath.ifEmpty { null })
  val cards = remember(onServer) { if (onServer == null) Folders.removable(context) else emptyList() }
  val mayBrowse = shownRight(app) >= RemoteRight.control

  Sheet(stringResource(R.string.save_to), close) {
    Group(title = onServer?.let { stringResource(R.string.remote_on_server, it) } ?: stringResource(R.string.on_this_device)) {
      folders.forEach { path -> row { Choice(R.drawable.ic_folder, Folders.title(context, path), place == SaveLocation.Folder(path)) { choose(SaveLocation.Folder(path)) } } }
      cards.forEach { card -> row { Choice(R.drawable.ic_sd_card, stringResource(R.string.sd_card), place == SaveLocation.Folder(card.path)) { choose(SaveLocation.Folder(card.path)) } } }
      row { LinkRow(stringResource(R.string.choose_folder), icon = R.drawable.ic_create_folder) { pick() } }
    }
    if (cloud.usable.isNotEmpty() && mayBrowse) Group(title = stringResource(R.string.in_the_cloud), footer = stringResource(R.string.cloud_note)) {
      cloud.usable.forEach { account -> row { LinkRow(account.name, account.detail, account.provider.logo, iconColor = Color.Unspecified) { browsing = account } } }
    } else if (cloud.usable.isNotEmpty()) Note(stringResource(R.string.remote_cloud_needs_control))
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
fun CloudFolderSheet(app: AppModel, account: CloudAccount, start: String, close: () -> Unit, action: String? = null, choose: (String) -> Unit) {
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
      if (!isMaterial) MainButton(action ?: stringResource(R.string.save_here), R.drawable.ic_check, problem == null) { choose(path) }
      else Row(horizontalArrangement = Arrangement.spacedBy(12.dp)) {
        FilledTonalButton({ isNaming = true }, Modifier.weight(1f)) { Text(stringResource(R.string.new_folder)) }
        Button({ choose(path) }, Modifier.weight(1f), enabled = problem == null) { Text(action ?: stringResource(R.string.save_here)) }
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
    if (!isMaterial && shown != null && text == null) Group { row { ActRow(stringResource(R.string.new_folder), R.drawable.ic_create_folder) { isNaming = true } } }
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
  val isMaterial = isMaterial
  val status = LocalStatusColors.current
  val color = if (isProblem) status.error else if (isWarning) status.warning else MaterialTheme.colorScheme.onSurfaceVariant
  // Swirl's own look lines it up with the words on the card above.
  Row(modifier.fillMaxWidth().padding(horizontal = if (isMaterial) 12.dp else 20.dp), Arrangement.spacedBy(if (isMaterial) 12.dp else 8.dp)) {
    Icon(painterResource(if (isProblem) R.drawable.ic_error else if (isWarning) R.drawable.ic_warning else R.drawable.ic_info), null, Modifier.size(20.dp), color)
    Text(text, color = color, style = MaterialTheme.typography.bodyMedium)
  }
}
