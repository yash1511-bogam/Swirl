package app.bitrig.swirl.ui.cloud

import android.content.Context
import android.net.Uri
import android.provider.OpenableColumns
import androidx.activity.compose.BackHandler
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.PickVisualMediaRequest
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.animation.AnimatedVisibility
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.LazyListScope
import androidx.compose.foundation.lazy.LazyRow
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.material3.pulltorefresh.PullToRefreshBox
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateMapOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.res.pluralStringResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.selected
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.state.ToggleableState
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import app.bitrig.swirl.R
import app.bitrig.swirl.engine.CloudAccount
import app.bitrig.swirl.engine.CloudItem
import app.bitrig.swirl.engine.CloudLocation
import app.bitrig.swirl.engine.Upload
import app.bitrig.swirl.engine.remote.RemoteRight
import app.bitrig.swirl.feel.LocalHaptics
import app.bitrig.swirl.feel.SwipeOption
import app.bitrig.swirl.feel.SwipeRow
import app.bitrig.swirl.player.PlayRequest
import app.bitrig.swirl.player.PlayerActivity
import app.bitrig.swirl.store.Problem
import app.bitrig.swirl.system.Folders
import app.bitrig.swirl.system.Format
import app.bitrig.swirl.ui.AppModel
import app.bitrig.swirl.ui.add.Chevron
import app.bitrig.swirl.ui.add.FindField
import app.bitrig.swirl.ui.add.GroupTitle
import app.bitrig.swirl.ui.add.IconTile
import app.bitrig.swirl.ui.add.Line
import app.bitrig.swirl.ui.add.MenuItem
import app.bitrig.swirl.ui.add.Refreshable
import app.bitrig.swirl.ui.add.captionStyle
import app.bitrig.swirl.ui.add.roomAround
import app.bitrig.swirl.ui.add.touchCard
import app.bitrig.swirl.ui.detail.FileNode
import app.bitrig.swirl.ui.parts.ActionIcon
import app.bitrig.swirl.ui.parts.AlertDialog
import app.bitrig.swirl.ui.parts.Bar
import app.bitrig.swirl.ui.parts.Card
import app.bitrig.swirl.ui.parts.Centered
import app.bitrig.swirl.ui.parts.DropdownMenu
import app.bitrig.swirl.ui.parts.DropdownMenuItem
import app.bitrig.swirl.ui.parts.Empty
import app.bitrig.swirl.ui.parts.Group
import app.bitrig.swirl.ui.parts.IconButton
import app.bitrig.swirl.ui.parts.LoadingIndicator
import app.bitrig.swirl.ui.parts.PageFrame
import app.bitrig.swirl.ui.parts.SearchField
import app.bitrig.swirl.ui.parts.Skeleton
import app.bitrig.swirl.ui.parts.TextButton
import app.bitrig.swirl.ui.parts.TextDialog
import app.bitrig.swirl.ui.parts.TriStateCheckbox
import app.bitrig.swirl.ui.parts.card
import app.bitrig.swirl.ui.parts.fileIcon
import app.bitrig.swirl.ui.parts.groupShape
import app.bitrig.swirl.ui.parts.hasLargeText
import app.bitrig.swirl.ui.parts.isPlayable
import app.bitrig.swirl.ui.parts.readable
import app.bitrig.swirl.ui.remote.shownRight
import app.bitrig.swirl.ui.shell.LocalSides
import app.bitrig.swirl.ui.shell.SidePage
import app.bitrig.swirl.ui.shell.Split
import app.bitrig.swirl.ui.shell.sideTop
import app.bitrig.swirl.ui.theme.LocalStatusColors
import app.bitrig.swirl.ui.theme.isMaterial
import java.io.File
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.withTimeoutOrNull

/** The files in one connection. */
@Composable
fun CloudBrowserPage(app: AppModel, id: String, start: String, back: () -> Unit) {
  val state by app.swirl.cloud.state.collectAsStateWithLifecycle()
  val uploads by app.swirl.cloud.uploads.collectAsStateWithLifecycle()
  val account = state.accounts.firstOrNull { it.id == id } ?: return Box(Modifier.fillMaxSize(), Alignment.Center) { LoadingIndicator() }
  val isMaterial = isMaterial
  val context = LocalContext.current
  val scope = rememberCoroutineScope()
  var path by rememberSaveable { mutableStateOf(start) }
  /** Folders that were already seen show at once while they're looked at again. */
  val seen = remember { mutableStateMapOf<String, List<CloudItem>>() }
  /** How many items there are in each that an encrypted connection's passwords don't decrypt. */
  val hiddenIn = remember { mutableStateMapOf<String, Int>() }
  var isLoading by remember { mutableStateOf(true) }
  var problem by remember { mutableStateOf<String?>(null) }
  var attempt by remember { mutableIntStateOf(0) }
  var query by rememberSaveable { mutableStateOf<String?>(null) }
  var selection by remember { mutableStateOf(emptySet<String>()) }
  /** In Swirl's own look, selecting can begin and go on with nothing selected. */
  var isSelecting by remember { mutableStateOf(false) }
  /** Whether it was pulled down, so that opening another folder doesn't look as if it was. */
  var isPulled by remember { mutableStateOf(false) }
  var isNaming by remember { mutableStateOf(false) }
  var deleting by remember { mutableStateOf(emptyList<CloudItem>()) }
  /** Renaming, moving, copying, links, searching inside folders, space and keeping in step: CloudManage.kt. */
  val manage = rememberCloudManage(app, id)

  LaunchedEffect(path, attempt, uploads.finished) {
    isLoading = true
    problem = null
    try {
      val found = app.swirl.cloud.folder(id, path)
      seen[path] = found.items.sortedWith { a, b -> if (a.isFolder != b.isFolder) (if (a.isFolder) -1 else 1) else FileNode.compare(a.name, b.name) }
      hiddenIn[path] = found.hidden
    } catch (e: CancellationException) {
      throw e
    } catch (e: Exception) {
      problem = e.localizedMessage
    }
    isLoading = false
    isPulled = false
  }
  fun endSelecting() {
    selection = emptySet()
    isSelecting = false
  }
  fun open(folder: String) {
    endSelecting()
    // Swirl's own look has a search field in every folder.
    if (!isMaterial) query = null
    path = folder
  }
  fun report(title: Int, error: Throwable) = app.swirl.stores.report(Problem(title, error.localizedMessage.orEmpty()))
  BackHandler(path.isNotEmpty()) { open(path.substringBeforeLast('/', "")) }
  BackHandler(selection.isNotEmpty() || isSelecting) { endSelecting() }

  fun send(files: List<Uri>) {
    if (files.isNotEmpty()) scope.launch { runCatching { upload(app, context, CloudLocation(id, path), files) }.onFailure { report(R.string.upload_files, it) } }
  }
  val pick = rememberLauncherForActivityResult(ActivityResultContracts.OpenMultipleDocuments()) { send(it) }
  // Android's own picker, which only gives away what's chosen.
  val pickPhotos = rememberLauncherForActivityResult(ActivityResultContracts.PickMultipleVisualMedia()) { send(it) }
  // A server can't read this phone's files, so they're only picked for this phone's own connections.
  val shownServer by app.swirl.remote.chosen.collectAsStateWithLifecycle()
  val notHere = stringResource(R.string.remote_upload_here_only)
  fun picking(launch: () -> Unit) {
    if (shownServer == null) launch() else app.swirl.stores.report(Problem(R.string.upload_files, notHere))
  }
  // Copying changes what's in a server's connections, which takes the right to manage there.
  val mayCopy = shownRight(app) >= RemoteRight.manage
  val all = seen[path]
  val shown = manage.results ?: all?.filter { it.name.contains(query.orEmpty().trim(), true) }
  CloudSearchEffect(app, manage, path, query)
  val chosen = (manage.results ?: all).orEmpty().filter { it.path in selection }
  val undecrypted = if (problem == null && manage.results == null) hiddenIn[path] ?: 0 else 0
  fun use(item: CloudItem) {
    if (item.isFolder) open(item.path) else if (isPlayable(item.name)) PlayerActivity.open(context, PlayRequest.cloud(CloudLocation(id, item.path), item.name))
  }
  fun toggle(item: CloudItem) {
    selection = if (item.path in selection) selection - item.path else selection + item.path
    if (!isMaterial) isSelecting = true
  }

  val own = uploads.items.filter { it.accountId == id }
  val arrived = uploads.done.filter { it.accountId == id }
  val unfinished by app.swirl.unfinished.state.collectAsStateWithLifecycle()
  // Only for services that keep unfinished uploads at all.
  val canTidy = unfinished.canTidy(id)
  LaunchedEffect(id, canTidy) { if (canTidy) app.swirl.unfinished.remember(id) }
  // On both sides of a fold, the second half is on the other one, and so is what there is to say about an empty folder.
  val fold = LocalSides.current
  val list = rememberLazyListState()
  val second = rememberLazyListState()
  val half = if (fold == null) shown.orEmpty().size else shown.orEmpty().size / 2
  val message: LazyListScope.(Dp) -> Unit = { above ->
    val failure = problem
    when {
      failure != null -> item("problem") {
        Centered(above) { Empty(stringResource(R.string.couldnt_open_folder), failure, icon = R.drawable.ic_cloud_off) { RetryButtons({ attempt++ }) { app.open("connect/edit/$id") } } }
      }
      shown == null -> item("loading") { if (isMaterial) Skeleton(Modifier.readable()) else Centered { LoadingIndicator() } }
      shown.isEmpty() && query.isNullOrBlank() -> item("empty") {
        Centered(above) { Empty(stringResource(R.string.empty_folder), stringResource(R.string.empty_folder_detail), icon = if (isMaterial) R.drawable.ic_folder_open else R.drawable.ic_line_folder) }
      }
      shown.isEmpty() -> item("none") { Centered(56.dp) { Empty(stringResource(R.string.no_results), stringResource(R.string.no_results_detail, query.orEmpty()), icon = R.drawable.ic_search) } }
    }
  }
  /** Those of the first or of the second side. */
  val entries: LazyListScope.(List<CloudItem>) -> Unit = { some ->
    if (problem == null) itemsIndexed(some, { _, item -> item.path }) { index, item ->
      if (isMaterial) ItemRow(
        item, item.path in selection, selection.isNotEmpty(), Modifier.readable().animateItem().clip(groupShape(index, some.size)), toggle = { toggle(item) }, open = { use(item) }) { deleting = listOf(item) }
      else AppleItem(item, item.path in selection, isSelecting || selection.isNotEmpty(), Modifier.animateItem(), { toggle(item) }, { use(item) }) { deleting = listOf(item) }
    }
  }
  val spacing = Arrangement.spacedBy(if (isMaterial) 2.dp else 8.dp)

  Split({
    SidePage { padding ->
      LazyColumn(Modifier.fillMaxSize(), second, roomAround(padding, padding.calculateTopPadding() + sideTop), verticalArrangement = spacing, horizontalAlignment = Alignment.CenterHorizontally) {
        message(0.dp)
        entries(shown.orEmpty().drop(half))
      }
    }
  }) { PageFrame(
    when {
      selection.isNotEmpty() -> pluralStringResource(R.plurals.selected_count, selection.size, selection.size)
      isMaterial || path.isEmpty() -> account.name
      else -> path.substringAfterLast('/')
    },
    account.detail.ifEmpty { null }.takeIf { isMaterial },
    // On the iPhone every folder is a page of its own.
    { if (isMaterial || path.isEmpty()) back() else open(path.substringBeforeLast('/', "")) },
    actions = {
      if (!isMaterial) {
        if (selection.isNotEmpty() || isSelecting) {
          ActionIcon(R.drawable.ic_line_trash, stringResource(R.string.delete), isEnabled = selection.isNotEmpty(), color = MaterialTheme.colorScheme.error) { deleting = chosen }
          CloudSelectionMenu(manage, chosen, canCopy = mayCopy)
          ActionIcon(R.drawable.ic_check, stringResource(R.string.done)) { endSelecting() }
        } else {
          AddToFolderMenu({ isNaming = true }, { picking { pickPhotos.launch(PickVisualMediaRequest(ActivityResultContracts.PickVisualMedia.ImageAndVideo)) } }) { picking { pick.launch(arrayOf("*/*")) } }
          ConnectionMenu(app, account, back) { close ->
            MenuItem(R.drawable.ic_line_check_circle, stringResource(R.string.select)) {
              close()
              isSelecting = true
            }
            MenuItem(R.drawable.ic_refresh, stringResource(R.string.refresh)) {
              close()
              attempt++
            }
            MenuItem(R.drawable.ic_sync, stringResource(R.string.keep_in_step_dots)) {
              close()
              manage.isKeepingInStep = true
            }
          }
        }
        return@PageFrame
      }
      if (selection.isNotEmpty()) {
        ActionIcon(R.drawable.ic_delete, stringResource(R.string.delete), color = MaterialTheme.colorScheme.error) { deleting = chosen }
        CloudSelectionMenu(manage, chosen, canCopy = mayCopy)
        ActionIcon(R.drawable.ic_close, stringResource(R.string.cancel)) { selection = emptySet() }
      } else {
        ActionIcon(R.drawable.ic_search, stringResource(R.string.search)) { query = if (query == null) "" else null }
        ActionIcon(R.drawable.ic_create_folder, stringResource(R.string.new_folder)) { isNaming = true }
        ActionIcon(R.drawable.ic_cloud_upload, stringResource(R.string.upload_files)) { picking { pick.launch(arrayOf("*/*")) } }
        ConnectionMenu(app, account, back) { close -> KeepInStepItem(close) { manage.isKeepingInStep = true } }
      }
    },
    isWide = !isMaterial,
  ) { padding ->
    val place = Modifier.padding(top = padding.calculateTopPadding()).fillMaxSize()
    if (!isMaterial) return@PageFrame Refreshable(
      isPulled && isLoading,
      {
        isPulled = true
        attempt++
      }, place,
    ) {
      // Every item is a card.
      LazyColumn(Modifier.fillMaxSize(), list, roomAround(padding, 4.dp), verticalArrangement = spacing, horizontalAlignment = Alignment.CenterHorizontally) {
        if (problem == null && (!shown.isNullOrEmpty() || !query.isNullOrEmpty())) item("search") { FindField(query.orEmpty(), { query = it }, stringResource(R.string.search), Modifier.padding(bottom = 4.dp)) }
        if (!query.isNullOrEmpty()) item("scope") { SearchScopeRow(manage, Modifier.padding(bottom = 4.dp)) }
        item("space") { SpaceLine(manage, Modifier.padding(horizontal = 4.dp)) }
        if (own.isNotEmpty()) item("uploads") { UploadCard(app, own, uploads.held) }
        if (arrived.isNotEmpty()) item("arrived") { FinishedCard(app, id, arrived) }
        if (unfinished.shows(id)) item("unfinished") { UnfinishedCard(app, id) }
        if (fold == null) message(0.dp)
        entries(shown.orEmpty().take(half))
        if (undecrypted > 0) item("undecrypted") { UndecryptedNote(undecrypted, Modifier.padding(horizontal = 4.dp, vertical = 8.dp)) }
      }
    }
    PullToRefreshBox(isLoading && all != null, { attempt++ }, place) {
      LazyColumn(Modifier.fillMaxSize(), list, roomAround(padding, 0.dp), verticalArrangement = spacing, horizontalAlignment = Alignment.CenterHorizontally) {
        item("path") { PathBar(account.name, path, Modifier.readable().padding(bottom = 8.dp), ::open) }
        query?.let { text -> item("search") { SearchField(text, { query = it }, stringResource(R.string.search), Modifier.readable().padding(bottom = 8.dp)) { query = null } } }
        if (query != null) item("scope") { SearchScopeRow(manage, Modifier.readable().padding(bottom = 8.dp)) }
        item("space") { SpaceLine(manage, Modifier.readable().padding(horizontal = 16.dp, vertical = 4.dp)) }
        if (own.isNotEmpty()) item("uploads") { UploadGroup(app, own, uploads.held) }
        if (arrived.isNotEmpty()) item("arrived") { FinishedGroup(app, id, arrived) }
        if (unfinished.shows(id)) item("unfinished") { UnfinishedGroup(app, id) }
        if (fold == null) message(56.dp)
        entries(shown.orEmpty().take(half))
        if (undecrypted > 0) item("undecrypted") { UndecryptedNote(undecrypted, Modifier.readable().padding(horizontal = 16.dp, vertical = 8.dp)) }
      }
    }
  } }

  if (isNaming) TextDialog(stringResource(R.string.new_folder), "", stringResource(R.string.name), stringResource(R.string.create), { isNaming = false }) { name ->
    isNaming = false
    scope.launch {
      runCatching { app.swirl.cloud.createFolder(id, if (path.isEmpty()) name else "$path/$name") }.onFailure { report(R.string.couldnt_create_folder, it) }
      attempt++
    }
  }
  CloudManageDialogs(app, manage, account, path) {
    endSelecting()
    attempt++
  }
  if (deleting.isNotEmpty()) DeleteDialog(account, deleting, { deleting = emptyList() }) {
    val items = deleting
    deleting = emptyList()
    endSelecting()
    scope.launch {
      isLoading = true
      runCatching { items.forEach { app.swirl.cloud.delete(id, it.path) } }.onFailure { report(R.string.couldnt_delete_everything, it) }
      attempt++
    }
  }
}

/** What can be put into a folder, in Swirl's own look. */
@Composable
private fun AddToFolderMenu(name: () -> Unit, photos: () -> Unit, upload: () -> Unit) {
  var isOpen by remember { mutableStateOf(false) }
  Box {
    ActionIcon(R.drawable.ic_add, stringResource(R.string.add)) { isOpen = true }
    DropdownMenu(isOpen, { isOpen = false }) {
      MenuItem(R.drawable.ic_create_folder, stringResource(R.string.new_folder)) {
        isOpen = false
        name()
      }
      MenuItem(R.drawable.ic_image, stringResource(R.string.upload_photos)) {
        isOpen = false
        photos()
      }
      MenuItem(R.drawable.ic_upload, stringResource(R.string.upload_files)) {
        isOpen = false
        upload()
      }
    }
  }
}

@Composable
private fun AppleItem(item: CloudItem, isSelected: Boolean, isSelecting: Boolean, modifier: Modifier, toggle: () -> Unit, open: () -> Unit, delete: () -> Unit) {
  val colors = MaterialTheme.colorScheme
  SwipeRow(
    if (isPlayable(item.name) && !item.isFolder) SwipeOption(R.drawable.ic_play, colors.primary, colors.onPrimary, open) else null, SwipeOption(R.drawable.ic_delete, colors.error, colors.onError, delete),
    RoundedCornerShape(18.dp), modifier, !isSelecting) { AppleItemCard(item, isSelected, isSelecting, toggle, open, delete) }
}

@Composable
private fun AppleItemCard(item: CloudItem, isSelected: Boolean, isSelecting: Boolean, toggle: () -> Unit, open: () -> Unit, delete: () -> Unit) {
  val haptics = LocalHaptics.current
  val colors = MaterialTheme.colorScheme
  var hasMenu by remember { mutableStateOf(false) }
  val canPlay = !item.isFolder && isPlayable(item.name)
  Row(
    Modifier.touchCard(
      RoundedCornerShape(18.dp), if (isSelecting) null else if (item.isFolder) stringResource(R.string.open) else if (canPlay) stringResource(R.string.play) else null, stringResource(R.string.more),
      hold = if (isSelecting) null else { { hasMenu = true } },
    ) {
      if (isSelecting) {
        haptics.select()
        toggle()
      } else open()
    }.fillMaxWidth().semantics { if (isSelecting) selected = isSelected }.padding(12.dp),
    Arrangement.spacedBy(12.dp), Alignment.CenterVertically,
  ) {
    AnimatedVisibility(isSelecting) { TriStateCheckbox(if (isSelected) ToggleableState.On else ToggleableState.Off, null) }
    IconTile(if (item.isFolder) R.drawable.ic_folder else fileIcon(item.name), if (item.isFolder) colors.primary else colors.onSurfaceVariant)
    Column(Modifier.weight(1f), Arrangement.spacedBy(2.dp)) {
      Text(item.name, style = MaterialTheme.typography.bodyMedium, fontWeight = FontWeight.Medium, maxLines = if (hasLargeText) 4 else 2, overflow = TextOverflow.Ellipsis)
      val detail = listOfNotNull(item.size?.let(Format::bytes), item.modified?.let(Format::moment)).joinToString(" · ")
      if (!item.isFolder && detail.isNotEmpty()) Text(detail, color = colors.onSurfaceVariant, style = captionStyle)
    }
    if (item.isFolder) Chevron()
    else if (canPlay) Box(Modifier.size(22.dp).background(colors.primary, CircleShape), Alignment.Center) { Icon(painterResource(R.drawable.ic_play), null, Modifier.size(16.dp), colors.onPrimary) }
    Box {
      DropdownMenu(hasMenu, { hasMenu = false }) {
        @Composable
        fun act(icon: Int, title: String, isDangerous: Boolean = false, run: () -> Unit) = MenuItem(icon, title, isDangerous = isDangerous) {
          hasMenu = false
          run()
        }
        if (item.isFolder) act(R.drawable.ic_line_folder, stringResource(R.string.open), run = open)
        if (canPlay) act(R.drawable.ic_play, stringResource(R.string.play), run = open)
        act(R.drawable.ic_line_check_circle, stringResource(R.string.select), run = toggle)
        act(R.drawable.ic_line_trash, stringResource(R.string.delete_dots), true, delete)
      }
    }
  }
}

/** The way to a folder, each part of which leads back there. */
@Composable
fun PathBar(root: String, path: String, modifier: Modifier = Modifier, open: (String) -> Unit) {
  val parts = path.split('/').filter { it.isNotEmpty() }
  val list = rememberLazyListState()
  LaunchedEffect(path) { list.animateScrollToItem(parts.size) }
  LazyRow(modifier.fillMaxWidth(), list, verticalAlignment = Alignment.CenterVertically) {
    itemsIndexed(listOf(root) + parts) { index, name ->
      val isLast = index == parts.size
      Row(verticalAlignment = Alignment.CenterVertically) {
        if (index > 0) Icon(painterResource(R.drawable.ic_chevron_right), null, Modifier.size(18.dp), MaterialTheme.colorScheme.outline)
        Text(
          name,
          Modifier.clip(CircleShape).background(if (isLast) MaterialTheme.colorScheme.secondaryContainer else Color.Transparent).clickable(role = Role.Button) {
            open(parts.take(index).joinToString("/"))
          }.padding(horizontal = 12.dp, vertical = 12.dp),
          if (isLast) MaterialTheme.colorScheme.onSecondaryContainer else MaterialTheme.colorScheme.onSurfaceVariant, style = MaterialTheme.typography.labelLarge,
          fontWeight = if (isLast) FontWeight.SemiBold else FontWeight.Normal, maxLines = 1)
      }
    }
  }
}

@Composable
private fun ItemRow(item: CloudItem, isSelected: Boolean, isSelecting: Boolean, modifier: Modifier, toggle: () -> Unit, open: () -> Unit, delete: () -> Unit) {
  val haptics = LocalHaptics.current
  var hasMenu by remember { mutableStateOf(false) }
  Row(
    modifier.fillMaxWidth().background(if (isSelected) MaterialTheme.colorScheme.secondaryContainer else card)
      .combinedClickable(
        onLongClick = toggle) {
        if (isSelecting) {
          haptics.select()
          toggle()
        } else open()
      }
      .semantics { if (isSelecting) selected = isSelected }.padding(start = 16.dp, end = 4.dp, top = 8.dp, bottom = 8.dp),
    Arrangement.spacedBy(16.dp), Alignment.CenterVertically,
  ) {
    Icon(
      painterResource(if (isSelected) R.drawable.ic_check_circle else if (item.isFolder) R.drawable.ic_folder else fileIcon(item.name)), null, Modifier.size(26.dp),
      if (item.isFolder || isSelected) MaterialTheme.colorScheme.primary else MaterialTheme.colorScheme.onSurfaceVariant)
    Column(Modifier.weight(1f).padding(vertical = 4.dp)) {
      Text(item.name, style = MaterialTheme.typography.bodyLarge, maxLines = 2, overflow = TextOverflow.Ellipsis)
      val detail = listOfNotNull(item.size?.let(Format::bytes), item.modified?.let(Format::moment)).joinToString(" · ")
      if (detail.isNotEmpty()) Text(detail, color = MaterialTheme.colorScheme.onSurfaceVariant, style = MaterialTheme.typography.bodySmall)
    }
    Box {
      IconButton({ hasMenu = true }) { Icon(painterResource(R.drawable.ic_more), stringResource(R.string.more), tint = MaterialTheme.colorScheme.onSurfaceVariant) }
      DropdownMenu(hasMenu, { hasMenu = false }, shape = MaterialTheme.shapes.large) {
        @Composable
        fun act(icon: Int, title: String, color: Color = MaterialTheme.colorScheme.onSurface, run: () -> Unit) = DropdownMenuItem(
          { Text(title, color = color) },
          {
            hasMenu = false
            run()
          }, leadingIcon = { Icon(painterResource(icon), null, tint = color) })
        if (item.isFolder) act(R.drawable.ic_folder_open, stringResource(R.string.open), run = open)
        else if (isPlayable(item.name)) act(R.drawable.ic_play, stringResource(R.string.play), run = open)
        act(R.drawable.ic_check_circle, stringResource(R.string.select), run = toggle)
        act(R.drawable.ic_delete, stringResource(R.string.delete_dots), MaterialTheme.colorScheme.error, delete)
      }
    }
  }
}

@Composable
private fun DeleteDialog(account: CloudAccount, items: List<CloudItem>, dismiss: () -> Unit, delete: () -> Unit) {
  val haptics = LocalHaptics.current
  LaunchedEffect(Unit) { haptics.warning() }
  AlertDialog(
  dismiss, { TextButton(delete) { Text(stringResource(R.string.delete), color = MaterialTheme.colorScheme.error) } },
  dismissButton = { TextButton(dismiss) { Text(stringResource(R.string.cancel)) } }, icon = { Icon(painterResource(R.drawable.ic_delete), null, tint = MaterialTheme.colorScheme.error) },
  title = { Text(items.singleOrNull()?.let { stringResource(R.string.delete_one_title, it.name) } ?: pluralStringResource(R.plurals.delete_many_title, items.size, items.size)) },
  text = { Text(if (items.any { it.isFolder }) stringResource(R.string.delete_folder_detail) else stringResource(R.string.delete_file_detail, account.name)) })
}

/** @param held Whether the conditions for transfers hold every upload back now. They keep what they sent. */
@Composable
private fun UploadGroup(app: AppModel, items: List<Upload>, held: Boolean) =
  Group(Modifier.readable().padding(bottom = 12.dp), stringResource(R.string.uploads), if (held) stringResource(R.string.uploads_wait) else null) {
    items.forEach { item -> row { UploadRow(app, item, !held) } }
  }

@Composable
private fun UploadCard(app: AppModel, items: List<Upload>, held: Boolean) = Column(Modifier.fillMaxWidth().padding(bottom = 12.dp), Arrangement.spacedBy(8.dp)) {
  GroupTitle(stringResource(R.string.uploads))
  Card(shape = RoundedCornerShape(20.dp)) {
    items.forEachIndexed { index, item ->
      if (index > 0) Line(16.dp)
      UploadRow(app, item, !held)
    }
  }
  if (held) Text(stringResource(R.string.uploads_wait), Modifier.padding(horizontal = 16.dp), MaterialTheme.colorScheme.onSurfaceVariant, style = captionStyle)
}

@Composable
private fun UploadRow(app: AppModel, item: Upload, isMoving: Boolean) {
  Row(Modifier.padding(start = 16.dp, end = 4.dp), Arrangement.spacedBy(8.dp), Alignment.CenterVertically) {
    Column(Modifier.weight(1f).padding(vertical = 8.dp), Arrangement.spacedBy(8.dp)) {
      Text(item.name, style = MaterialTheme.typography.bodyMedium, maxLines = 1, overflow = TextOverflow.MiddleEllipsis)
      if (item.problem != null) {
        val next = item.nextTry?.let { stringResource(R.string.next_try_at, Format.time(it)) }
        Text(listOfNotNull(item.problem, next).joinToString(" · "), color = MaterialTheme.colorScheme.error, style = MaterialTheme.typography.bodySmall)
      } else Bar(if (item.size > 0) item.sent.toDouble() / item.size else 0.0, LocalStatusColors.current.upload, isMoving = isMoving)
    }
    if (item.problem != null) ActionIcon(R.drawable.ic_refresh, stringResource(R.string.try_again)) { app.swirl.cloud.retryUpload(item.id) }
    ActionIcon(R.drawable.ic_cancel, stringResource(R.string.cancel)) { app.swirl.cloud.cancelUpload(item.id) }
  }
}

/** The engine reads files by their path, so picked ones are copied to the cache first. */
private suspend fun upload(app: AppModel, context: Context, to: CloudLocation, files: List<Uri>) {
  // The engine has to stay for this, also if picking them took a while.
  val swirl = app.swirl
  swirl.preparing.update { it + 1 }
  swirl.hold("upload")
  try {
    val copies = copies(context, files)
    swirl.cloud.upload(to.account, to.path, copies).join()
    // Until the engine says that it has them.
    withTimeoutOrNull(5_000) { swirl.cloud.uploads.first { it.items.isNotEmpty() } }
  } finally {
    swirl.preparing.update { it - 1 }
    swirl.release("upload")
  }
}

private suspend fun copies(context: Context, files: List<Uri>): List<String> =
  withContext(Dispatchers.IO) {
    val folder = File(context.cacheDir, "uploads/${System.nanoTime()}")
    files.map { uri ->
      val name = context.contentResolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)?.use { if (it.moveToFirst()) it.getString(0) else null } ?: uri.lastPathSegment ?: "file"
      File(folder, name.replace('/', '_')).also { Folders.copy(context, uri, it) }.path
    }
  }
