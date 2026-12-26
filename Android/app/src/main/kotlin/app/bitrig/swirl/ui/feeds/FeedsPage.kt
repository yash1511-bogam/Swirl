package app.bitrig.swirl.ui.feeds

import android.content.Intent
import androidx.compose.animation.animateColorAsState
import androidx.compose.foundation.background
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
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Button
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.FilledTonalIconButton
import androidx.compose.material3.FilterChip
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.pulltorefresh.PullToRefreshBox
import androidx.compose.material3.pulltorefresh.PullToRefreshDefaults
import androidx.compose.material3.pulltorefresh.rememberPullToRefreshState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.core.net.toUri
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import app.bitrig.swirl.R
import app.bitrig.swirl.engine.Feed
import app.bitrig.swirl.engine.FeedItem
import app.bitrig.swirl.feel.LocalHaptics
import app.bitrig.swirl.feel.SwipeOption
import app.bitrig.swirl.feel.SwipeRow
import app.bitrig.swirl.system.Folders
import app.bitrig.swirl.system.Format
import app.bitrig.swirl.ui.AppModel
import app.bitrig.swirl.ui.SheetContent
import app.bitrig.swirl.ui.parts.ActionIcon
import app.bitrig.swirl.ui.parts.Centered
import app.bitrig.swirl.ui.parts.Empty
import app.bitrig.swirl.ui.parts.LocalFloatingSpace
import app.bitrig.swirl.ui.parts.PageFrame
import app.bitrig.swirl.ui.parts.SearchField
import app.bitrig.swirl.ui.parts.card
import app.bitrig.swirl.ui.parts.readable
import app.bitrig.swirl.ui.theme.LocalStatusColors

/** New torrents from RSS and Atom feeds. */
@Composable
fun FeedsPage(app: AppModel) {
  val state by app.swirl.feeds.state.collectAsStateWithLifecycle()
  val store = app.swirl.feeds
  var chosen by rememberSaveable { mutableStateOf<String?>(null) }
  var query by rememberSaveable { mutableStateOf<String?>(null) }
  val feed = state.feeds.firstOrNull { it.id == chosen }
  val items = (feed?.let { state.items[it.id].orEmpty() } ?: state.items.values.flatten())
    .filter { it.title.contains(query.orEmpty().trim(), true) }.sortedByDescending { it.published ?: 0.0 }
  val pull = rememberPullToRefreshState()

  PageFrame(
    stringResource(R.string.feeds), if (state.unread > 0) "${Format.number(state.unread)} ${stringResource(R.string.unread).lowercase()}" else null,
    actions = {
      if (state.feeds.isNotEmpty()) {
        ActionIcon(R.drawable.ic_search, stringResource(R.string.search_feeds)) { query = if (query == null) "" else null }
        ActionIcon(R.drawable.ic_done_all, stringResource(R.string.mark_all_read), isEnabled = state.unread > 0) { store.markAllRead(feed?.id) }
      }
      ActionIcon(R.drawable.ic_add, stringResource(R.string.add_feed)) { app.sheet = SheetContent.Feed() }
    },
  ) { padding ->
    if (state.feeds.isEmpty()) return@PageFrame Box(Modifier.fillMaxSize().padding(padding), Alignment.Center) {
      Empty(stringResource(R.string.no_feeds), stringResource(R.string.no_feeds_detail), Modifier.padding(bottom = 80.dp), R.drawable.ic_rss) {
        Button({ app.sheet = SheetContent.Feed() }) { Text(stringResource(R.string.add_feed)) }
      }
    }
    PullToRefreshBox(
      state.isRefreshing, { store.refreshAll() }, Modifier.padding(top = padding.calculateTopPadding()).fillMaxSize(), pull,
      indicator = { PullToRefreshDefaults.LoadingIndicator(pull, state.isRefreshing, Modifier.align(Alignment.TopCenter)) },
    ) {
      LazyColumn(
        Modifier.fillMaxSize(), contentPadding = PaddingValues(start = 16.dp, end = 16.dp, bottom = 16.dp + padding.calculateBottomPadding() + LocalFloatingSpace.current),
        verticalArrangement = Arrangement.spacedBy(8.dp), horizontalAlignment = Alignment.CenterHorizontally,
      ) {
        query?.let { text -> item("search") { SearchField(text, { query = it }, stringResource(R.string.search_feeds), Modifier.readable()) { query = null } } }
        item("feeds") { FeedChips(state.feeds, chosen, { state.unread(it) }, state.unread) { chosen = it } }
        if (feed != null) item("rule") { FeedRule(app, feed) { chosen = null } }
        if (items.isEmpty()) item("empty") { Centered(if (feed == null) 0.dp else 160.dp) { Empty(stringResource(R.string.no_items), stringResource(R.string.no_items_detail), icon = R.drawable.ic_inbox) } }
        items(items, { it.feedID + it.id }) { item ->
          val colors = MaterialTheme.colorScheme
          SwipeRow(
            if (item.isDownloaded) null else SwipeOption(R.drawable.ic_download, colors.primary, colors.onPrimary) { app.download(item) },
            SwipeOption(if (item.isRead) R.drawable.ic_unread else R.drawable.ic_read, colors.tertiary, colors.onTertiary) { store.mark(item, !item.isRead) },
            MaterialTheme.shapes.largeIncreased, Modifier.readable().animateItem()) { ItemCard(app, item, state.feeds.firstOrNull { it.id == item.feedID }?.title.orEmpty().takeIf { feed == null }) }
        }
      }
    }
  }
}

@Composable
private fun FeedChips(feeds: List<Feed>, chosen: String?, unread: (String) -> Int, all: Int, choose: (String?) -> Unit) {
  val haptics = LocalHaptics.current
  @Composable
  fun Chip(id: String?, title: String, count: Int) = FilterChip(
    chosen == id,
    {
      if (chosen != id) haptics.select()
      choose(id)
    }, { Text(if (count > 0) "$title  ${Format.number(count)}" else title, maxLines = 1) }, shape = MaterialTheme.shapes.large,
    leadingIcon = { Icon(painterResource(if (id == null) R.drawable.ic_inbox else R.drawable.ic_rss), null, Modifier.size(18.dp)) })
  val list = rememberLazyListState()
  LaunchedEffect(chosen) { list.animateScrollToItem((feeds.indexOfFirst { it.id == chosen } + 1).coerceAtLeast(0), -48) }
  LazyRow(Modifier.readable(), list, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
    item { Chip(null, stringResource(R.string.all_feeds), all) }
    items(feeds, { it.id }) { Chip(it.id, it.title, unread(it.id)) }
  }
}

/** What a feed downloads by itself. */
@Composable
private fun FeedRule(app: AppModel, feed: Feed, gone: () -> Unit) {
  var filter by remember(feed.id) { mutableStateOf(feed.autoDownloadFilter) }
  val haptics = LocalHaptics.current
  var isLeaving by remember { mutableStateOf(false) }
  LaunchedEffect(isLeaving) { if (isLeaving) haptics.warning() }
  fun save() {
    haptics.success()
    app.swirl.feeds.setFilter(feed.id, filter.trim())
  }
  Column(Modifier.readable().clip(MaterialTheme.shapes.extraLarge).background(card).padding(12.dp), Arrangement.spacedBy(8.dp)) {
    OutlinedTextField(
      filter, { filter = it }, Modifier.fillMaxWidth(), label = { Text(stringResource(R.string.auto_download)) }, placeholder = { Text(stringResource(R.string.optional_keywords)) },
      supportingText = { Text(stringResource(R.string.auto_download_rule)) }, singleLine = true, shape = MaterialTheme.shapes.large, leadingIcon = { Icon(painterResource(R.drawable.ic_bolt), null) },
      trailingIcon = { if (filter.trim() != feed.autoDownloadFilter) IconButton(::save) { Icon(painterResource(R.drawable.ic_check), stringResource(R.string.save), tint = MaterialTheme.colorScheme.primary) } },
      keyboardOptions = KeyboardOptions(imeAction = ImeAction.Done), keyboardActions = KeyboardActions(onDone = { save() }))
    Row(verticalAlignment = Alignment.CenterVertically) {
      Text(feed.lastRefreshed?.let { Format.ago(it) }.orEmpty(), Modifier.weight(1f).padding(start = 12.dp), MaterialTheme.colorScheme.onSurfaceVariant, style = MaterialTheme.typography.bodySmall)
      TextButton({ app.swirl.feeds.refresh(feed.id) }) { Text(stringResource(R.string.refresh)) }
      TextButton({ isLeaving = true }) { Text(stringResource(R.string.unsubscribe), color = MaterialTheme.colorScheme.error) }
    }
  }
  if (isLeaving) AlertDialog(
    { isLeaving = false }, {
      TextButton({
        isLeaving = false
        app.swirl.feeds.remove(feed.id)
        gone()
      }) { Text(stringResource(R.string.unsubscribe), color = MaterialTheme.colorScheme.error) }
    },
    dismissButton = { TextButton({ isLeaving = false }) { Text(stringResource(R.string.cancel)) } }, title = { Text(stringResource(R.string.unsubscribe_title, feed.title)) })
}

@Composable
private fun ItemCard(app: AppModel, item: FeedItem, feedTitle: String?) {
  val context = LocalContext.current
  var hasMenu by remember { mutableStateOf(false) }
  val dot by animateColorAsState(if (item.isRead) Color.Transparent else MaterialTheme.colorScheme.primary, label = "unread")
  val unread = stringResource(R.string.unread)
  Row(
    Modifier.fillMaxWidth().clip(MaterialTheme.shapes.largeIncreased).background(card)
      .combinedClickable(onLongClick = { hasMenu = true }) {
        app.swirl.feeds.mark(item, true)
        hasMenu = true
      }
      .semantics { if (!item.isRead) stateDescription = unread }.padding(start = 12.dp, end = 12.dp, top = 12.dp, bottom = 12.dp),
    Arrangement.spacedBy(12.dp), Alignment.CenterVertically,
  ) {
    Box(Modifier.size(9.dp).clip(CircleShape).background(dot))
    Column(Modifier.weight(1f), Arrangement.spacedBy(3.dp)) {
      Text(item.title, style = MaterialTheme.typography.bodyLarge, fontWeight = if (item.isRead) FontWeight.Normal else FontWeight.SemiBold, maxLines = 3, overflow = TextOverflow.Ellipsis)
      Text(listOfNotNull(feedTitle, item.published?.let(Format::ago), item.size?.let(Format::bytes)).joinToString(" · "), color = MaterialTheme.colorScheme.onSurfaceVariant, style = MaterialTheme.typography.bodySmall)
    }
    if (item.isDownloaded) Icon(painterResource(R.drawable.ic_check_circle), stringResource(R.string.in_your_list), Modifier.padding(12.dp), LocalStatusColors.current.upload)
    else FilledTonalIconButton({ app.download(item) }, enabled = item.torrentURL != null || item.link != null) {
      Icon(painterResource(R.drawable.ic_download), stringResource(R.string.download_action))
    }
    Box {
      DropdownMenu(hasMenu, { hasMenu = false }, shape = MaterialTheme.shapes.large) {
        DropdownMenuItem(
          { Text(stringResource(if (item.isRead) R.string.mark_unread else R.string.mark_read)) }, { hasMenu = false; app.swirl.feeds.mark(item, !item.isRead) },
          leadingIcon = { Icon(painterResource(if (item.isRead) R.drawable.ic_unread else R.drawable.ic_read), null) })
        item.link?.let { link ->
          DropdownMenuItem(
            { Text(stringResource(R.string.open_in_browser)) }, { hasMenu = false; Folders.start(context, Intent(Intent.ACTION_VIEW, link.toUri())) },
            leadingIcon = { Icon(painterResource(R.drawable.ic_web), null) })
        }
      }
    }
  }
}
