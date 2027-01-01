package app.bitrig.swirl.ui.cloud

import android.content.Context
import android.content.Intent
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.Stable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalResources
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import app.bitrig.swirl.R
import app.bitrig.swirl.engine.CloudAccount
import app.bitrig.swirl.engine.CloudCapabilities
import app.bitrig.swirl.engine.CloudItem
import app.bitrig.swirl.engine.CloudLocation
import app.bitrig.swirl.engine.CloudSpace
import app.bitrig.swirl.engine.NamedChoice
import app.bitrig.swirl.engine.remote.RemoteRight
import app.bitrig.swirl.engine.remote.RemoteRights
import app.bitrig.swirl.store.Problem
import app.bitrig.swirl.ui.AppModel
import app.bitrig.swirl.ui.add.CloudFolderSheet
import app.bitrig.swirl.ui.add.MainButton
import app.bitrig.swirl.ui.add.Note
import app.bitrig.swirl.ui.detail.FileNode
import app.bitrig.swirl.ui.parts.ActionIcon
import app.bitrig.swirl.ui.parts.AlertDialog
import app.bitrig.swirl.ui.parts.ChoiceRow
import app.bitrig.swirl.ui.parts.DropdownMenu
import app.bitrig.swirl.ui.parts.DropdownMenuItem
import app.bitrig.swirl.ui.parts.Group
import app.bitrig.swirl.ui.parts.LinkRow
import app.bitrig.swirl.ui.parts.Sheet
import app.bitrig.swirl.ui.parts.SwitchRow
import app.bitrig.swirl.ui.parts.TextButton
import app.bitrig.swirl.ui.parts.TextDialog
import app.bitrig.swirl.ui.parts.logo
import app.bitrig.swirl.ui.remote.shownRight
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.serialization.json.JsonObject

/**
 * What the browser knows of its connection's service, the search inside folders, and what renaming, moving, copying, links
 * and keeping folders in step show. Only what the service can do is offered (`cloud.capabilities`).
 */
@Stable
class CloudManageState(val account: String) {
  var capabilities by mutableStateOf(CloudCapabilities())
  var space by mutableStateOf<CloudSpace?>(null)
  var searchesInside by mutableStateOf(false)
  /** What the service found, or null when it isn't searching inside folders. */
  var results by mutableStateOf<List<CloudItem>?>(null)
  var isSearching by mutableStateOf(false)
  var renaming by mutableStateOf<CloudItem?>(null)
  var moving by mutableStateOf(emptyList<CloudItem>())
  var copying by mutableStateOf(emptyList<CloudItem>())
  var sharing by mutableStateOf<CloudItem?>(null)
  var isKeepingInStep by mutableStateOf(false)
  var notice by mutableStateOf<String?>(null)
  var isWorking by mutableStateOf(false)
}

@Composable
fun rememberCloudManage(app: AppModel, account: String): CloudManageState {
  val state = remember(account) { CloudManageState(account) }
  // On a server, only what this phone's rights there allow as well.
  val right = shownRight(app)
  LaunchedEffect(account, right) {
    runCatching { app.swirl.manage.capabilities(account) }.onSuccess { state.capabilities = it.allowedFor(right) }
    // Some servers only say once connected that they can't. Then there's simply nothing to show.
    if (state.capabilities.hasSpace) runCatching { app.swirl.manage.space(account) }.onSuccess { state.space = it }
  }
  return state
}

/** Searches every folder inside with the service's own search, a moment after typing stops. */
@Composable
fun CloudSearchEffect(app: AppModel, state: CloudManageState, folder: String, query: String?) {
  LaunchedEffect(state.searchesInside, folder, query) {
    val text = query?.trim().orEmpty()
    if (!state.searchesInside || text.isEmpty()) {
      state.results = null
      state.isSearching = false
      return@LaunchedEffect
    }
    state.isSearching = true
    delay(400)
    try {
      state.results = app.swirl.manage.search(state.account, folder, text).sortedWith { a, b ->
        if (a.isFolder != b.isFolder) (if (a.isFolder) -1 else 1) else FileNode.compare(a.path, b.path)
      }
    } catch (e: CancellationException) {
      throw e
    } catch (e: Exception) {
      state.results = emptyList()
      app.swirl.stores.report(Problem(R.string.couldnt_search, e.localizedMessage.orEmpty()))
    }
    state.isSearching = false
  }
}

/** This folder only, or every folder inside it too. */
@Composable
fun SearchScopeRow(state: CloudManageState, modifier: Modifier = Modifier) {
  if (!state.capabilities.canSearch) return
  Group(modifier) { row { SwitchRow(stringResource(R.string.search_folders_inside), state.searchesInside, icon = R.drawable.ic_search) { state.searchesInside = it } } }
}

/** The free space, where the service says it. */
@Composable
fun SpaceLine(state: CloudManageState, modifier: Modifier = Modifier) {
  val summary = state.space?.summary ?: return
  Row(modifier.fillMaxWidth().semantics(mergeDescendants = true) {}, Arrangement.spacedBy(8.dp), Alignment.CenterVertically) {
    Icon(painterResource(R.drawable.ic_storage), null, Modifier.size(18.dp), MaterialTheme.colorScheme.onSurfaceVariant)
    Text(summary, style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
  }
}

/**
 * What can be done with what's chosen, beyond deleting it.
 * @param canCopy False on a server where this phone may not change what's in its connections, which copying does.
 */
@Composable
fun CloudSelectionMenu(state: CloudManageState, items: List<CloudItem>, canCopy: Boolean = true) {
  // Nothing to offer, such as on a server where this phone may only look into its connections.
  if (!canCopy && !state.capabilities.canRename && !state.capabilities.canMove && !state.capabilities.canShare) return
  var isOpen by remember { mutableStateOf(false) }
  Box {
    ActionIcon(R.drawable.ic_more, stringResource(R.string.more), isEnabled = items.isNotEmpty()) { isOpen = true }
    DropdownMenu(isOpen, { isOpen = false }, shape = MaterialTheme.shapes.large) {
      @Composable
      fun act(icon: Int, title: String, run: () -> Unit) = DropdownMenuItem(
        { Text(title) },
        {
          isOpen = false
          run()
        }, leadingIcon = { Icon(painterResource(icon), null) })
      val single = items.singleOrNull()
      val can = state.capabilities
      if (single != null && can.canRename) act(R.drawable.ic_edit, stringResource(R.string.rename_dots)) { state.renaming = single }
      if (single != null && can.canShare && (!single.isFolder || can.canShareFolders)) act(R.drawable.ic_link, stringResource(R.string.share_link_dots)) { state.sharing = single }
      if (can.canMove) act(R.drawable.ic_move, stringResource(R.string.move_to_dots)) { state.moving = items }
      if (canCopy) act(R.drawable.ic_copy, stringResource(R.string.copy_to_dots)) { state.copying = items }
    }
  }
}

/** Opens the folders kept in step with this connection, from its menu. */
@Composable
fun KeepInStepItem(close: () -> Unit, open: () -> Unit) = DropdownMenuItem(
  { Text(stringResource(R.string.keep_in_step_dots)) },
  {
    close()
    open()
  }, leadingIcon = { Icon(painterResource(R.drawable.ic_sync), null) })

/** Renaming, moving, copying, links, keeping in step, and what they say afterwards. */
@Composable
fun CloudManageDialogs(app: AppModel, state: CloudManageState, account: CloudAccount, folder: String, reload: () -> Unit) {
  val scope = rememberCoroutineScope()
  val resources = LocalResources.current
  val manage = app.swirl.manage
  // A server's copies go through the server, and are in its list of uploads.
  val onServer = app.swirl.remote.chosen.collectAsStateWithLifecycle().value != null
  fun work(title: Int, run: suspend () -> Unit) {
    state.isWorking = true
    scope.launch {
      try {
        run()
      } catch (e: CancellationException) {
        throw e
      } catch (e: Exception) {
        app.swirl.stores.report(Problem(title, e.localizedMessage.orEmpty()))
      }
      state.isWorking = false
      reload()
    }
  }

  state.renaming?.let { item ->
    TextDialog(
      stringResource(R.string.rename), item.name, stringResource(R.string.name), stringResource(R.string.rename), { state.renaming = null },
      isValid = { isValidName(it.trim()) && it.trim() != item.name },
    ) { name ->
      state.renaming = null
      work(R.string.couldnt_rename) { manage.rename(state.account, item.path, name.trim()) }
    }
  }
  if (state.moving.isNotEmpty()) {
    val items = state.moving
    CloudFolderSheet(app, account, folder, { state.moving = emptyList() }, action = stringResource(R.string.move_here)) { target ->
      state.moving = emptyList()
      work(R.string.couldnt_move_everything) { manage.move(state.account, items.map { it.path }, target) }
    }
  }
  if (state.copying.isNotEmpty()) {
    val items = state.copying
    CopySheet(app, account, folder, { state.copying = emptyList() }) { place ->
      state.copying = emptyList()
      work(R.string.couldnt_copy_everything) {
        val outcome = manage.copy(state.account, items.map { it.path }, place)
        if (outcome.queued > 0) state.notice = resources.getString(if (onServer) R.string.copied_through_server else R.string.copied_through_device, outcome.queued)
      }
    }
  }
  state.sharing?.let { item -> ShareSheet(app, state, item) { state.sharing = null } }
  if (state.isKeepingInStep) SyncSheet(app, CloudLocation(account.id, folder)) { state.isKeepingInStep = false }
  state.notice?.let { text ->
    AlertDialog({ state.notice = null }, { TextButton({ state.notice = null }) { Text(stringResource(R.string.ok)) } }, title = { Text(stringResource(R.string.cloud_copying)) }, text = { Text(text) })
  }
}

/** Chooses a connection, then a folder in it. */
@Composable
private fun CopySheet(app: AppModel, account: CloudAccount, folder: String, close: () -> Unit, copy: (CloudLocation) -> Unit) {
  val cloud by app.swirl.cloud.state.collectAsStateWithLifecycle()
  val chosenServer by app.swirl.remote.chosen.collectAsStateWithLifecycle()
  var target by remember { mutableStateOf<CloudAccount?>(null) }
  val chosen = target
  if (chosen != null) {
    return CloudFolderSheet(app, chosen, if (chosen.id == account.id) folder else "", { target = null }, action = stringResource(R.string.copy_here)) { path ->
      copy(CloudLocation(chosen.id, path))
    }
  }
  Sheet(stringResource(R.string.copy_to), close) {
    Group(footer = stringResource(if (chosenServer != null) R.string.cloud_copy_note_server else R.string.cloud_copy_note)) {
      cloud.usable.forEach { each -> row { LinkRow(each.name, each.detail.ifEmpty { null }, each.provider.logo, iconColor = androidx.compose.ui.graphics.Color.Unspecified) { target = each } } }
    }
  }
}

/** Makes a link that anyone who has it can open, for as long as chosen where the service lets links end. */
@Composable
private fun ShareSheet(app: AppModel, state: CloudManageState, item: CloudItem, close: () -> Unit) {
  val context = LocalContext.current
  val scope = rememberCoroutineScope()
  val lifetimes = state.capabilities.linkLifetimes
  var lifetime by remember { mutableStateOf(lifetimes.firstOrNull()) }
  var link by remember { mutableStateOf<String?>(null) }
  var problem by remember { mutableStateOf<String?>(null) }
  var isMaking by remember { mutableStateOf(false) }
  Sheet(item.name, close, bottom = {
    val made = link
    if (made == null) {
      MainButton(stringResource(R.string.make_link), R.drawable.ic_link, !isMaking) {
        isMaking = true
        problem = null
        scope.launch {
          try {
            link = app.swirl.manage.shareLink(state.account, item.path, lifetime?.id)
          } catch (e: CancellationException) {
            throw e
          } catch (e: Exception) {
            problem = e.localizedMessage
          }
          isMaking = false
        }
      }
    } else {
      MainButton(stringResource(R.string.share_link), R.drawable.ic_share) { share(context, made) }
    }
  }) {
    if (lifetimes.isNotEmpty()) Group {
      row { ChoiceRow(stringResource(R.string.link_lasts), lifetimes, lifetime ?: lifetimes.first(), { it.title }) { lifetime = it; link = null } }
    }
    Note(stringResource(R.string.link_note))
    link?.let { made ->
      Group {
        // Android 13 and later say themselves that it was copied, and the app does before that.
        row { LinkRow(made, stringResource(R.string.copy_link), R.drawable.ic_copy) { app.copy(made) } }
      }
    }
    problem?.let { Note(it, Modifier.padding(top = 4.dp), isProblem = true) }
  }
}

private fun share(context: Context, link: String) {
  val send = Intent(Intent.ACTION_SEND).setType("text/plain").putExtra(Intent.EXTRA_TEXT, link)
  context.startActivity(Intent.createChooser(send, null).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
}

/** As the engine checks them: not empty, not too long, no slash or control characters. */
internal fun isValidName(name: String) =
  name.isNotEmpty() && name != "." && name != ".." && name.toByteArray().size <= 255 && '/' !in name && name.none { it.code < 32 || it.code == 127 }

/** Its name, for the engine's choices. */
internal fun NamedChoice.name() = title.ifEmpty { id }

/**
 * What of it a device with these rights may use on a server, as RemoteKit's Rights.swift has it: searching and the free space need
 * control, and renaming, moving, copying and links change what's in the connection, which needs manage. This phone's own have it all.
 */
internal fun CloudCapabilities.allowedFor(right: RemoteRight): CloudCapabilities {
  val methods = mapOf(
    "rename" to "cloud.rename", "move" to "cloud.move", "copy" to "cloud.copy", "share" to "cloud.share", "shareFolders" to "cloud.share",
    "space" to "cloud.space", "search" to "cloud.search",
  )
  val kept = capabilities.filter { name -> methods[name]?.let { method -> (RemoteRights.needs(method, JsonObject(emptyMap())) ?: RemoteRight.manage) <= right } ?: true }
  return CloudCapabilities(kept, if ("share" in kept) linkLifetimes else emptyList())
}
