package app.bitrig.swirl.ui.cloud

import android.content.Context
import android.net.Uri
import android.provider.OpenableColumns
import androidx.activity.compose.BackHandler
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.LazyRow
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.LoadingIndicator
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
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
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import app.bitrig.swirl.R
import app.bitrig.swirl.engine.CloudAccount
import app.bitrig.swirl.engine.CloudItem
import app.bitrig.swirl.engine.CloudLocation
import app.bitrig.swirl.engine.Upload
import app.bitrig.swirl.feel.LocalHaptics
import app.bitrig.swirl.player.PlayRequest
import app.bitrig.swirl.player.PlayerActivity
import app.bitrig.swirl.store.Problem
import app.bitrig.swirl.system.Folders
import app.bitrig.swirl.system.Format
import app.bitrig.swirl.ui.AppModel
import app.bitrig.swirl.ui.detail.FileNode
import app.bitrig.swirl.ui.parts.ActionIcon
import app.bitrig.swirl.ui.parts.Bar
import app.bitrig.swirl.ui.parts.Centered
import app.bitrig.swirl.ui.parts.Empty
import app.bitrig.swirl.ui.parts.Group
import app.bitrig.swirl.ui.parts.PageFrame
import app.bitrig.swirl.ui.parts.SearchField
import app.bitrig.swirl.ui.parts.Skeleton
import app.bitrig.swirl.ui.parts.TextDialog
import app.bitrig.swirl.ui.parts.card
import app.bitrig.swirl.ui.parts.fileIcon
import app.bitrig.swirl.ui.parts.groupShape
import app.bitrig.swirl.ui.parts.isPlayable
import app.bitrig.swirl.ui.parts.readable
import app.bitrig.swirl.ui.theme.LocalStatusColors
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import java.io.File

/** The files in one connection. */
@Composable
fun CloudBrowserPage(app: AppModel, id: String, start: String, back: () -> Unit) {
  val state by app.swirl.cloud.state.collectAsStateWithLifecycle()
  val uploads by app.swirl.cloud.uploads.collectAsStateWithLifecycle()
  val account = state.accounts.firstOrNull { it.id == id } ?: return Box(Modifier.fillMaxSize(), Alignment.Center) { LoadingIndicator() }
  val context = LocalContext.current
  val scope = rememberCoroutineScope()
  var path by rememberSaveable { mutableStateOf(start) }
  /** Folders that were already seen show at once while they're looked at again. */
  val seen = remember { mutableStateMapOf<String, List<CloudItem>>() }
  var isLoading by remember { mutableStateOf(true) }
  var problem by remember { mutableStateOf<String?>(null) }
  var attempt by remember { mutableIntStateOf(0) }
  var query by rememberSaveable { mutableStateOf<String?>(null) }
  var selection by remember { mutableStateOf(emptySet<String>()) }
  var isNaming by remember { mutableStateOf(false) }
  var deleting by remember { mutableStateOf(emptyList<CloudItem>()) }

  LaunchedEffect(path, attempt, uploads.finished) {
    isLoading = true
    problem = null
    try {
      seen[path] = app.swirl.cloud.list(id, path).sortedWith { a, b -> if (a.isFolder != b.isFolder) (if (a.isFolder) -1 else 1) else FileNode.compare(a.name, b.name) }
    } catch (e: CancellationException) {
      throw e
    } catch (e: Exception) {
      problem = e.localizedMessage
    }
    isLoading = false
  }
  fun open(folder: String) {
    selection = emptySet()
    path = folder
  }
  fun report(title: Int, error: Throwable) = app.swirl.stores.report(Problem(title, error.localizedMessage.orEmpty()))
  BackHandler(path.isNotEmpty()) { open(path.substringBeforeLast('/', "")) }
  BackHandler(selection.isNotEmpty()) { selection = emptySet() }

  val pick = rememberLauncherForActivityResult(ActivityResultContracts.OpenMultipleDocuments()) { files ->
    if (files.isNotEmpty()) scope.launch { runCatching { upload(app, context, CloudLocation(id, path), files) }.onFailure { report(R.string.upload_files, it) } }
  }
  val all = seen[path]
  val shown = all?.filter { it.name.contains(query.orEmpty().trim(), true) }

  PageFrame(
    if (selection.isEmpty()) account.name else pluralStringResource(R.plurals.selected_count, selection.size, selection.size), account.detail.ifEmpty { null }, back,
    actions = {
      if (selection.isNotEmpty()) {
        ActionIcon(R.drawable.ic_delete, stringResource(R.string.delete), color = MaterialTheme.colorScheme.error) { deleting = all.orEmpty().filter { it.path in selection } }
        ActionIcon(R.drawable.ic_close, stringResource(R.string.cancel)) { selection = emptySet() }
      } else {
        ActionIcon(R.drawable.ic_search, stringResource(R.string.search)) { query = if (query == null) "" else null }
        ActionIcon(R.drawable.ic_create_folder, stringResource(R.string.new_folder)) { isNaming = true }
        ActionIcon(R.drawable.ic_cloud_upload, stringResource(R.string.upload_files)) { pick.launch(arrayOf("*/*")) }
        ConnectionMenu(app, account, back)
      }
    },
  ) { padding ->
    PullToRefreshBox(isLoading && all != null, { attempt++ }, Modifier.padding(top = padding.calculateTopPadding()).fillMaxSize()) {
      LazyColumn(
        Modifier.fillMaxSize(), contentPadding = PaddingValues(start = 16.dp, end = 16.dp, bottom = 16.dp + padding.calculateBottomPadding()), verticalArrangement = Arrangement.spacedBy(2.dp),
        horizontalAlignment = Alignment.CenterHorizontally,
      ) {
        item("path") { PathBar(account.name, path, Modifier.readable().padding(bottom = 8.dp), ::open) }
        query?.let { text -> item("search") { SearchField(text, { query = it }, stringResource(R.string.search), Modifier.readable().padding(bottom = 8.dp)) { query = null } } }
        val own = uploads.items.filter { it.accountId == id }
        if (own.isNotEmpty()) item("uploads") { UploadGroup(app, own) }
        val failure = problem
        when {
          failure != null -> item("problem") {
            Centered(56.dp) { Empty(stringResource(R.string.couldnt_open_folder), failure, icon = R.drawable.ic_cloud_off) { RetryButtons({ attempt++ }) { app.open("connect/edit/$id") } } }
          }
          shown == null -> item("loading") { Skeleton(Modifier.readable()) }
          shown.isEmpty() && query.isNullOrBlank() -> item("empty") { Centered(56.dp) { Empty(stringResource(R.string.empty_folder), stringResource(R.string.empty_folder_detail), icon = R.drawable.ic_folder_open) } }
          shown.isEmpty() -> item("none") { Centered(56.dp) { Empty(stringResource(R.string.no_results), stringResource(R.string.no_results_detail, query.orEmpty()), icon = R.drawable.ic_search) } }
          else -> itemsIndexed(shown, { _, item -> item.path }) { index, item ->
            ItemRow(
              item, item.path in selection, selection.isNotEmpty(), Modifier.readable().animateItem().clip(groupShape(index, shown.size)),
              toggle = { selection = if (item.path in selection) selection - item.path else selection + item.path },
              open = {
                if (item.isFolder) open(item.path)
                else if (isPlayable(item.name)) PlayerActivity.open(context, PlayRequest.cloud(CloudLocation(id, item.path), item.name))
              }) { deleting = listOf(item) }
          }
        }
      }
    }
  }

  if (isNaming) TextDialog(stringResource(R.string.new_folder), "", stringResource(R.string.name), stringResource(R.string.create), { isNaming = false }) { name ->
    isNaming = false
    scope.launch {
      runCatching { app.swirl.cloud.createFolder(id, if (path.isEmpty()) name else "$path/$name") }.onFailure { report(R.string.couldnt_create_folder, it) }
      attempt++
    }
  }
  if (deleting.isNotEmpty()) DeleteDialog(account, deleting, { deleting = emptyList() }) {
    val items = deleting
    deleting = emptyList()
    selection = emptySet()
    scope.launch {
      isLoading = true
      runCatching { items.forEach { app.swirl.cloud.delete(id, it.path) } }.onFailure { report(R.string.couldnt_delete_everything, it) }
      attempt++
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

@Composable
private fun UploadGroup(app: AppModel, items: List<Upload>) = Group(Modifier.readable().padding(bottom = 12.dp), stringResource(R.string.uploads)) {
  items.forEach { item ->
    row {
      Row(Modifier.padding(start = 16.dp, end = 4.dp), Arrangement.spacedBy(8.dp), Alignment.CenterVertically) {
        Column(Modifier.weight(1f).padding(vertical = 8.dp), Arrangement.spacedBy(8.dp)) {
          Text(item.name, style = MaterialTheme.typography.bodyMedium, maxLines = 1, overflow = TextOverflow.MiddleEllipsis)
          if (item.problem != null) Text(item.problem, color = MaterialTheme.colorScheme.error, style = MaterialTheme.typography.bodySmall)
          else Bar(if (item.size > 0) item.sent.toDouble() / item.size else 0.0, LocalStatusColors.current.upload, isMoving = true)
        }
        if (item.problem != null) ActionIcon(R.drawable.ic_refresh, stringResource(R.string.try_again)) { app.swirl.cloud.retryUpload(item.id) }
        ActionIcon(R.drawable.ic_cancel, stringResource(R.string.cancel)) { app.swirl.cloud.cancelUpload(item.id) }
      }
    }
  }
}

/** The engine reads files by their path, so picked ones are copied to the cache first. */
private suspend fun upload(app: AppModel, context: Context, to: CloudLocation, files: List<Uri>) {
  val copies = withContext(Dispatchers.IO) {
    val folder = File(context.cacheDir, "uploads/${System.nanoTime()}")
    files.map { uri ->
      val name = context.contentResolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)?.use { if (it.moveToFirst()) it.getString(0) else null } ?: uri.lastPathSegment ?: "file"
      File(folder, name.replace('/', '_')).also { Folders.copy(context, uri, it) }.path
    }
  }
  app.swirl.cloud.upload(to.account, to.path, copies)
}
