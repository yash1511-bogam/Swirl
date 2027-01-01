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
import androidx.compose.foundation.lazy.LazyListState
import androidx.compose.foundation.lazy.LazyRow
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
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
import androidx.compose.ui.layout.layout
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.core.net.toUri
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import app.bitrig.swirl.R
import app.bitrig.swirl.engine.Feed
import app.bitrig.swirl.engine.FeedItem
import app.bitrig.swirl.engine.FeedState
import app.bitrig.swirl.feel.LocalHaptics
import app.bitrig.swirl.feel.SwipeOption
import app.bitrig.swirl.feel.SwipeRow
import app.bitrig.swirl.system.Folders
import app.bitrig.swirl.system.Format
import app.bitrig.swirl.ui.AppModel
import app.bitrig.swirl.ui.SheetContent
import app.bitrig.swirl.ui.add.FindField
import app.bitrig.swirl.ui.add.MenuItem
import app.bitrig.swirl.ui.add.Refreshable
import app.bitrig.swirl.ui.add.WidePage
import app.bitrig.swirl.ui.add.captionStyle
import app.bitrig.swirl.ui.add.roomAround
import app.bitrig.swirl.ui.add.takes
import app.bitrig.swirl.ui.add.touchCard
import app.bitrig.swirl.ui.parts.ActionIcon
import app.bitrig.swirl.ui.parts.AlertDialog
import app.bitrig.swirl.ui.parts.Button
import app.bitrig.swirl.ui.parts.OutlinedButton
import app.bitrig.swirl.ui.parts.Centered
import app.bitrig.swirl.ui.parts.DropdownMenu
import app.bitrig.swirl.ui.parts.DropdownMenuItem
import app.bitrig.swirl.ui.parts.Empty
import app.bitrig.swirl.ui.parts.FilledTonalIconButton
import app.bitrig.swirl.ui.parts.FilterChip
import app.bitrig.swirl.ui.parts.LocalFloatingSpace
import app.bitrig.swirl.ui.parts.PageFrame
import app.bitrig.swirl.ui.parts.SearchField
import app.bitrig.swirl.ui.parts.TextButton
import app.bitrig.swirl.ui.parts.card
import app.bitrig.swirl.ui.parts.hasLargeText
import app.bitrig.swirl.ui.parts.readable
import app.bitrig.swirl.ui.shell.LocalSides
import app.bitrig.swirl.ui.shell.SidePage
import app.bitrig.swirl.ui.shell.Split
import app.bitrig.swirl.ui.shell.sideTop
import app.bitrig.swirl.ui.theme.LocalIsDark
import app.bitrig.swirl.ui.theme.LocalStatusColors
import app.bitrig.swirl.ui.theme.isMaterial

/** New torrents from RSS and Atom feeds. */
@Composable
fun FeedsPage(app: AppModel) {
  val state by app.swirl.feeds.state.collectAsStateWithLifecycle()
  val store = app.swirl.feeds
  var chosen by rememberSaveable { mutableStateOf<String?>(null) }
  var query by rememberSaveable { mutableStateOf<String?>(null) }
  var part by rememberSaveable { mutableStateOf(FeedPart.Items) }
  val files = rememberFeedFiles(app)
  val rights = feedRights(app)
  val lookOnly = lookOnlyFeedWords(app, rights)
  if (part != FeedPart.Items) return FeedPartsPage(app, part) { part = it }
  val feed = state.feeds.firstOrNull { it.id == chosen }
  val items = (feed?.let { state.items[it.id].orEmpty() } ?: state.items.values.flatten())
    .filter { it.title.contains(query.orEmpty().trim(), true) }.sortedByDescending { it.published ?: 0.0 }
  val pull = rememberPullToRefreshState()
  val list = rememberLazyListState()
  val second = rememberLazyListState()
  // On both sides of a fold, the second half is on the other one, and so is what there is to say where there's nothing.
  val fold = LocalSides.current
  val half = if (fold == null) items.size else items.size / 2
  if (!isMaterial) return AppleFeedsPage(app, state, feed, items, half, list, second, query.orEmpty(), { query = it }, { part = it }, files, rights, lookOnly) { chosen = it }

  val beginning = @Composable { place: Modifier ->
    Empty(stringResource(R.string.no_feeds), lookOnly ?: stringResource(R.string.no_feeds_detail), place, R.drawable.ic_rss) {
      Button({ app.sheet = SheetContent.Feed() }, enabled = rights.changes) { Text(stringResource(R.string.add_feed)) }
      OutlinedButton(files.importFeeds, enabled = rights.changes) { Text(stringResource(R.string.feeds_import_feeds)) }
    }
  }
  val nothing = @Composable { Empty(stringResource(R.string.no_items), stringResource(R.string.no_items_detail), icon = R.drawable.ic_inbox) }
  val card = @Composable { item: FeedItem, place: Modifier ->
    val colors = MaterialTheme.colorScheme
    SwipeRow(
      if (item.isDownloaded || !rights.downloads) null else SwipeOption(R.drawable.ic_download, colors.primary, colors.onPrimary) { app.download(item) },
      if (!rights.marks) null else SwipeOption(if (item.isRead) R.drawable.ic_unread else R.drawable.ic_read, colors.tertiary, colors.onTertiary) { store.mark(item, !item.isRead) },
      MaterialTheme.shapes.largeIncreased, place) { ItemCard(app, item, rights, state.feeds.firstOrNull { it.id == item.feedID }?.title.orEmpty().takeIf { feed == null }) }
  }

  Split({
    SidePage { padding ->
      LazyColumn(Modifier.fillMaxSize(), second, roomAround(padding, padding.calculateTopPadding() + sideTop), verticalArrangement = Arrangement.spacedBy(8.dp)) {
        if (state.feeds.isEmpty()) item("beginning") { Centered { beginning(Modifier) } }
        else if (items.isEmpty()) item("empty") { Centered { nothing() } }
        items(items.drop(half), { it.feedID + it.id }) { item -> card(item, Modifier.animateItem()) }
      }
    }
  }) { PageFrame(
    stringResource(R.string.feeds), if (state.unread > 0) "${Format.number(state.unread)} ${stringResource(R.string.unread).lowercase()}" else null,
    actions = {
      if (state.feeds.isNotEmpty()) {
        ActionIcon(R.drawable.ic_search, stringResource(R.string.search_feeds)) { query = if (query == null) "" else null }
        ActionIcon(R.drawable.ic_done_all, stringResource(R.string.mark_all_read), isEnabled = state.unread > 0 && rights.marks) { store.markAllRead(feed?.id) }
      }
      ActionIcon(R.drawable.ic_add, stringResource(R.string.add_feed), isEnabled = rights.changes) { app.sheet = SheetContent.Feed() }
    },
  ) { padding ->
    if (state.feeds.isEmpty()) return@PageFrame Box(Modifier.fillMaxSize().padding(padding), Alignment.Center) { if (fold == null) beginning(Modifier.padding(bottom = 80.dp)) }
    val whole = Modifier.padding(top = padding.calculateTopPadding()).fillMaxSize()
    val page = @Composable {
      LazyColumn(
        Modifier.fillMaxSize(), list, contentPadding = PaddingValues(start = 16.dp, end = 16.dp, bottom = 16.dp + padding.calculateBottomPadding() + LocalFloatingSpace.current),
        verticalArrangement = Arrangement.spacedBy(8.dp), horizontalAlignment = Alignment.CenterHorizontally,
      ) {
        item("parts") { FeedPartPicker(FeedPart.Items, Modifier.readable()) { part = it } }
        lookOnlyFeedNote(lookOnly, Modifier.readable())
        query?.let { text -> item("search") { SearchField(text, { query = it }, stringResource(R.string.search_feeds), Modifier.readable()) { query = null } } }
        item("feeds") { FeedChips(state.feeds, chosen, { state.unread(it) }, state.unread, Modifier.readable(), choose = { chosen = it }) }
        if (feed != null) item("rule") { FeedRuleBar(app, feed, Modifier.readable().animateItem()) { part = FeedPart.Rules } }
        if (items.isEmpty() && fold == null) item("empty") { Centered(if (feed == null) 0.dp else 160.dp) { nothing() } }
        items(items.take(half), { it.feedID + it.id }) { item -> card(item, Modifier.readable().animateItem()) }
      }
    }
    // Without the right to have them looked at now, there's nothing to pull for: the server looks at them by itself.
    if (rights.marks) PullToRefreshBox(
      state.isRefreshing, { store.refreshAll() }, whole, pull,
      indicator = { PullToRefreshDefaults.LoadingIndicator(pull, state.isRefreshing, Modifier.align(Alignment.TopCenter)) },
    ) { page() } else Box(whole) { page() }
  } }
}

/**
 * In Swirl's own look, over the whole width. New feeds come from the button that adds everything.
 * @param half How many are on this side of a fold.
 */
@Composable
private fun AppleFeedsPage(
  app: AppModel, state: FeedState, feed: Feed?, items: List<FeedItem>, half: Int, list: LazyListState, second: LazyListState, query: String, search: (String) -> Unit,
  pick: (FeedPart) -> Unit, files: FeedFiles, rights: FeedRights, lookOnly: String?, choose: (String?) -> Unit,
) {
  val store = app.swirl.feeds
  val haptics = LocalHaptics.current
  var leaving by remember { mutableStateOf<Feed?>(null) }
  val fold = LocalSides.current
  val beginning = @Composable {
    Empty(stringResource(R.string.no_feeds), lookOnly ?: stringResource(R.string.no_feeds_detail), icon = R.drawable.ic_rss) {
      Button({ app.sheet = SheetContent.Feed() }, enabled = rights.changes) { Text(stringResource(R.string.add_feed)) }
      OutlinedButton(files.importFeeds, enabled = rights.changes) { Text(stringResource(R.string.feeds_import_feeds)) }
    }
  }
  val nothing = @Composable {
    if (query.isBlank()) Empty(stringResource(R.string.no_items), stringResource(R.string.no_items_detail), icon = R.drawable.ic_line_tray)
    else Empty(stringResource(R.string.no_results), stringResource(R.string.no_results_detail, query), icon = R.drawable.ic_search)
  }
  val card = @Composable { item: FeedItem, place: Modifier -> AppleItemCard(app, item, rights, state.feeds.firstOrNull { it.id == item.feedID }?.title.orEmpty(), place) }
  Split({
    SidePage { padding ->
      LazyColumn(Modifier.fillMaxSize(), second, roomAround(padding, padding.calculateTopPadding() + sideTop), verticalArrangement = Arrangement.spacedBy(12.dp)) {
        if (state.feeds.isEmpty()) item("beginning") { Centered { beginning() } }
        else if (items.isEmpty()) item("empty") { Centered { nothing() } }
        items(items.drop(half), { it.feedID + it.id }) { item -> card(item, Modifier.animateItem()) }
      }
    }
  }) { WidePage(
    stringResource(R.string.feeds),
    actions = {
      // As far from the edge as the cards.
      if (state.feeds.isNotEmpty()) ActionIcon(R.drawable.ic_check, stringResource(R.string.mark_all_read), Modifier.padding(end = 10.dp), rights.marks && items.any { !it.isRead }) {
        haptics.select()
        store.markAllRead(feed?.id)
      }
    },
  ) { padding ->
    if (state.feeds.isEmpty()) return@WidePage Box(Modifier.fillMaxSize().padding(padding).padding(bottom = LocalFloatingSpace.current).verticalScroll(rememberScrollState()), Alignment.Center) { if (fold == null) beginning() }
    // Without the right to have them looked at now, there's nothing to pull for: the server looks at them by itself.
    Refreshable(state.isRefreshing, { store.refreshAll() }, Modifier.padding(top = padding.calculateTopPadding()).fillMaxSize(), isEnabled = rights.marks) {
      LazyColumn(Modifier.fillMaxSize(), list, contentPadding = roomAround(padding, 4.dp), verticalArrangement = Arrangement.spacedBy(12.dp)) {
        item("parts") { FeedPartPicker(FeedPart.Items, Modifier.fillMaxWidth(), choose = pick) }
        lookOnlyFeedNote(lookOnly, Modifier.fillMaxWidth())
        item("search") { FindField(query, search, stringResource(R.string.search_feeds)) }
        item("feeds") { FeedChips(state.feeds, feed?.id, { state.unread(it) }, state.unread, Modifier.fillMaxWidth().acrossPage().takes(44.dp), choose) { feed, close ->
          MenuItem(R.drawable.ic_settings, stringResource(R.string.feed_settings_dots)) { close(); app.open("feeds/feed/${feed.id}") }
          MenuItem(R.drawable.ic_bolt, stringResource(R.string.new_rule_dots), isEnabled = rights.changes) { close(); app.open("feeds/rule/new/${feed.id}") }
          MenuItem(R.drawable.ic_check, stringResource(R.string.mark_all_read), isEnabled = state.unread(feed.id) > 0 && rights.marks) { close(); store.markAllRead(feed.id) }
          MenuItem(R.drawable.ic_delete, stringResource(R.string.unsubscribe), isDangerous = true, isEnabled = rights.changes) { close(); leaving = feed }
        } }
        if (feed != null) item("rule") { FeedRuleBar(app, feed, Modifier.animateItem()) { pick(FeedPart.Rules) } }
        if (items.isEmpty() && fold == null) item("empty") { Centered(120.dp) { nothing() } }
        items(items.take(half), { it.feedID + it.id }) { item -> card(item, Modifier.animateItem()) }
      }
    }
  } }
  leaving?.let { chosen ->
    LeaveDialog(chosen, { leaving = null }) {
      leaving = null
      store.remove(chosen.id)
      if (feed?.id == chosen.id) choose(null)
    }
  }
}

/** Runs to the edges of the page, past the room around everything else on it. */
private fun Modifier.acrossPage() = layout { measurable, constraints ->
  val side = 16.dp.roundToPx()
  val width = constraints.maxWidth + side * 2
  val placeable = measurable.measure(constraints.copy(minWidth = width, maxWidth = width))
  layout(constraints.maxWidth, placeable.height) { placeable.place(-side, 0) }
}

@Composable
private fun AppleItemCard(app: AppModel, item: FeedItem, rights: FeedRights, feedTitle: String, modifier: Modifier) {
  val context = LocalContext.current
  val haptics = LocalHaptics.current
  val colors = MaterialTheme.colorScheme
  val shape = RoundedCornerShape(20.dp)
  var hasMenu by remember { mutableStateOf(false) }
  val dot by animateColorAsState(if (item.isRead) Color.Transparent else colors.primary, label = "unread")
  val unread = stringResource(R.string.unread)
  val canDownload = !item.isDownloaded && (item.torrentURL != null || item.link != null) && rights.downloads
  SwipeRow(
    if (canDownload) SwipeOption(R.drawable.ic_arrow_down, colors.primary, colors.onPrimary) { app.download(item) } else null,
    if (!rights.marks) null else SwipeOption(if (item.isRead) R.drawable.ic_unread else R.drawable.ic_check, if (LocalIsDark.current) Color(0xFF6D7CFF) else Color(0xFF6155F5), Color.White) { app.swirl.feeds.mark(item, !item.isRead) }, shape, modifier,
  ) {
    Row(
      Modifier.touchCard(shape, stringResource(if (rights.marks) R.string.mark_read else R.string.more), stringResource(R.string.more), { hasMenu = true }) {
        if (!item.isRead) haptics.select()
        if (rights.marks) app.swirl.feeds.mark(item, true) else hasMenu = true
      }.fillMaxWidth().semantics { if (!item.isRead) stateDescription = unread }.padding(16.dp),
      Arrangement.spacedBy(12.dp), Alignment.CenterVertically,
    ) {
      Box(Modifier.size(9.dp).clip(CircleShape).background(dot))
      Column(Modifier.weight(1f), Arrangement.spacedBy(4.dp)) {
        Text(
          item.title, style = MaterialTheme.typography.bodyMedium, fontWeight = if (item.isRead) FontWeight.Normal else FontWeight.SemiBold, maxLines = if (hasLargeText) 6 else 3, overflow = TextOverflow.Ellipsis)
        Text(
          listOfNotNull(feedTitle.ifEmpty { null }, item.published?.let(Format::ago), item.size?.let(Format::bytes)).joinToString(" · "), color = colors.onSurfaceVariant, style = captionStyle,
          maxLines = if (hasLargeText) 3 else 1, overflow = TextOverflow.Ellipsis)
      }
      Box(Modifier.takes(44.dp)) {
        if (item.isDownloaded) Icon(painterResource(R.drawable.ic_check_circle), stringResource(R.string.in_your_list), Modifier.padding(11.dp).size(26.dp), LocalStatusColors.current.upload)
        else FilledTonalIconButton({ app.download(item) }, enabled = canDownload) { Icon(painterResource(R.drawable.ic_arrow_down), stringResource(R.string.download_action), Modifier.size(22.dp)) }
        DropdownMenu(hasMenu, { hasMenu = false }) {
          @Composable
          fun act(icon: Int, title: String, isEnabled: Boolean = true, run: () -> Unit) = MenuItem(icon, title, isEnabled = isEnabled) {
            hasMenu = false
            run()
          }
          if (canDownload) act(R.drawable.ic_arrow_down, stringResource(R.string.download_action)) { app.download(item) }
          act(R.drawable.ic_bolt, stringResource(R.string.feedrule_from_item), rights.changes) { app.open("feeds/rule/item/${item.feedID}/${item.id}") }
          act(if (item.isRead) R.drawable.ic_unread else R.drawable.ic_check, stringResource(if (item.isRead) R.string.mark_unread else R.string.mark_read), rights.marks) { app.swirl.feeds.mark(item, !item.isRead) }
          item.webPage?.let { link -> act(R.drawable.ic_web, stringResource(R.string.open_in_browser)) { Folders.start(context, Intent(Intent.ACTION_VIEW, link.toUri())) } }
        }
      }
    }
  }
}

@Composable
private fun FeedChips(feeds: List<Feed>, chosen: String?, unread: (String) -> Int, all: Int, modifier: Modifier, choose: (String?) -> Unit, menu: (@Composable (Feed, () -> Unit) -> Unit)? = null) {
  val haptics = LocalHaptics.current
  val isMaterial = isMaterial
  @Composable
  fun Chip(id: String?, title: String, count: Int, hold: (() -> Unit)? = null) = FilterChip(
    chosen == id,
    {
      if (chosen != id) haptics.select()
      choose(id)
    },
    {
      if (isMaterial) Text(if (count > 0) "$title  ${Format.number(count)}" else title, maxLines = 1)
      else Row(horizontalArrangement = Arrangement.spacedBy(8.dp), verticalAlignment = Alignment.CenterVertically) {
        Text(title, maxLines = 1)
        if (count > 0) Text(Format.number(count), color = if (chosen == id) Color.White.copy(alpha = 0.8f) else MaterialTheme.colorScheme.onSurfaceVariant, style = MaterialTheme.typography.labelMediumEmphasized.copy(fontFeatureSettings = "tnum"))
      }
    }, shape = MaterialTheme.shapes.large, holdLabel = stringResource(R.string.more), hold = hold,
    leadingIcon = {
      // Swirl's own look has waves for all of them and a mast for one, like the iPhone.
      Icon(painterResource(if (isMaterial) (if (id == null) R.drawable.ic_inbox else R.drawable.ic_rss) else if (id == null) R.drawable.ic_rss else R.drawable.ic_tracker), null, Modifier.size(18.dp))
    })
  val list = rememberLazyListState()
  LaunchedEffect(chosen) { list.animateScrollToItem((feeds.indexOfFirst { it.id == chosen } + 1).coerceAtLeast(0), -48) }
  LazyRow(modifier, list, contentPadding = PaddingValues(horizontal = if (isMaterial) 0.dp else 16.dp), horizontalArrangement = Arrangement.spacedBy(8.dp)) {
    item { Chip(null, stringResource(R.string.all_feeds), all) }
    items(feeds, { it.id }) { feed ->
      if (menu == null) return@items Chip(feed.id, feed.title, unread(feed.id))
      var isOpen by remember { mutableStateOf(false) }
      Box {
        Chip(feed.id, feed.title, unread(feed.id)) {
          haptics.lift()
          isOpen = true
        }
        DropdownMenu(isOpen, { isOpen = false }) { menu(feed) { isOpen = false } }
      }
    }
  }
}

@Composable
private fun LeaveDialog(feed: Feed, close: () -> Unit, leave: () -> Unit) {
  val haptics = LocalHaptics.current
  LaunchedEffect(Unit) { haptics.warning() }
  AlertDialog(
    close, { TextButton(leave) { Text(stringResource(R.string.unsubscribe), color = MaterialTheme.colorScheme.error) } },
    dismissButton = { TextButton(close) { Text(stringResource(R.string.cancel)) } }, title = { Text(stringResource(R.string.unsubscribe_title, feed.title)) })
}

@Composable
private fun ItemCard(app: AppModel, item: FeedItem, rights: FeedRights, feedTitle: String?) {
  val context = LocalContext.current
  var hasMenu by remember { mutableStateOf(false) }
  val dot by animateColorAsState(if (item.isRead) Color.Transparent else MaterialTheme.colorScheme.primary, label = "unread")
  val unread = stringResource(R.string.unread)
  Row(
    Modifier.fillMaxWidth().clip(MaterialTheme.shapes.largeIncreased).background(card)
      .combinedClickable(onLongClick = { hasMenu = true }) {
        if (rights.marks) app.swirl.feeds.mark(item, true)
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
    else FilledTonalIconButton({ app.download(item) }, enabled = rights.downloads && (item.torrentURL != null || item.link != null)) {
      Icon(painterResource(R.drawable.ic_download), stringResource(R.string.download_action))
    }
    Box {
      DropdownMenu(hasMenu, { hasMenu = false }, shape = MaterialTheme.shapes.large) {
        DropdownMenuItem(
          { Text(stringResource(if (item.isRead) R.string.mark_unread else R.string.mark_read)) }, { hasMenu = false; app.swirl.feeds.mark(item, !item.isRead) },
          leadingIcon = { Icon(painterResource(if (item.isRead) R.drawable.ic_unread else R.drawable.ic_read), null) }, enabled = rights.marks)
        item.webPage?.let { link ->
          DropdownMenuItem(
            { Text(stringResource(R.string.open_in_browser)) }, { hasMenu = false; Folders.start(context, Intent(Intent.ACTION_VIEW, link.toUri())) },
            leadingIcon = { Icon(painterResource(R.drawable.ic_web), null) })
        }
        DropdownMenuItem(
          { Text(stringResource(R.string.feedrule_from_item)) }, { hasMenu = false; app.open("feeds/rule/item/${item.feedID}/${item.id}") },
          leadingIcon = { Icon(painterResource(R.drawable.ic_bolt), null) }, enabled = rights.changes)
      }
    }
  }
}
