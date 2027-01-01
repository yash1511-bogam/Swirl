package app.bitrig.swirl.ui.transfers

import androidx.activity.compose.BackHandler
import androidx.activity.compose.ReportDrawnWhen
import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.expandVertically
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.shrinkVertically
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
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.input.nestedscroll.nestedScroll
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalResources
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.res.pluralStringResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import app.bitrig.swirl.R
import app.bitrig.swirl.engine.Activity
import app.bitrig.swirl.engine.Torrent
import app.bitrig.swirl.engine.TransferPriority
import app.bitrig.swirl.engine.remote.RemoteRight
import app.bitrig.swirl.feel.LocalHaptics
import app.bitrig.swirl.feel.SwipeOption
import app.bitrig.swirl.feel.SwipeRow
import app.bitrig.swirl.feel.dragHandle
import app.bitrig.swirl.feel.opensInto
import app.bitrig.swirl.feel.rememberPullState
import app.bitrig.swirl.feel.rememberReorderState
import app.bitrig.swirl.feel.reorderable
import app.bitrig.swirl.feel.selectsWithTwoFingers
import app.bitrig.swirl.service.Background
import app.bitrig.swirl.store.SortKey
import app.bitrig.swirl.store.SwipeAction
import app.bitrig.swirl.store.Swirl
import app.bitrig.swirl.store.Transfers
import app.bitrig.swirl.system.Format
import app.bitrig.swirl.ui.AppModel
import app.bitrig.swirl.ui.Filter
import app.bitrig.swirl.ui.SheetContent
import app.bitrig.swirl.ui.add.roomAround
import app.bitrig.swirl.ui.categories.CategoryChip
import app.bitrig.swirl.ui.categories.categoriesOf
import app.bitrig.swirl.ui.categories.categoryFilters
import app.bitrig.swirl.ui.categories.categoryName
import app.bitrig.swirl.ui.parts.ActionIcon
import app.bitrig.swirl.ui.parts.Empty
import app.bitrig.swirl.ui.parts.FilledTonalButton
import app.bitrig.swirl.ui.parts.FilterChip
import app.bitrig.swirl.ui.parts.LayeredArrow
import app.bitrig.swirl.ui.parts.LocalFloatingSpace
import app.bitrig.swirl.ui.parts.LocalPageSide
import app.bitrig.swirl.ui.parts.PageFrame
import app.bitrig.swirl.ui.parts.SearchField
import app.bitrig.swirl.ui.parts.greeting
import app.bitrig.swirl.ui.parts.icon
import app.bitrig.swirl.ui.parts.plus
import app.bitrig.swirl.ui.parts.readable
import app.bitrig.swirl.ui.remote.RemoteBanner
import app.bitrig.swirl.ui.remote.ServerSwitchButton
import app.bitrig.swirl.ui.remote.shownRight
import app.bitrig.swirl.ui.shell.LocalSides
import app.bitrig.swirl.ui.shell.SidePage
import app.bitrig.swirl.ui.shell.Split
import app.bitrig.swirl.ui.shell.sideTop
import app.bitrig.swirl.ui.theme.LocalStatusColors
import app.bitrig.swirl.ui.theme.isMaterial
import java.util.Calendar

/**
 * The transfers in Android's own design, as cards that can be swiped, held, dragged and opened.
 * @param hasPanes Whether a transfer opens beside the list instead of over it.
 * @param openSidebar Opens the sidebar of a foldable that has room for one.
 */
@Composable
fun TransfersPage(app: AppModel, hasPanes: Boolean, openSidebar: (() -> Unit)?, pickTorrent: () -> Unit) {
  val state by app.transfers.state.collectAsStateWithLifecycle()
  val prefs by app.swirl.prefs.state.collectAsStateWithLifecycle()
  val settings by app.settings.state.collectAsStateWithLifecycle()
  val context = LocalContext.current
  val waiting by remember(context) { Background.conditions(context).waiting }.collectAsStateWithLifecycle()
  // The list is fully drawn once the engine's transfers are in it, or it says there are none: what a cold start waits for.
  ReportDrawnWhen { state.hasLoaded }
  val haptics = LocalHaptics.current
  val list = rememberLazyListState()
  // On both sides of a fold, the cards go on on the other one.
  val fold = LocalSides.current
  val second = rememberLazyListState()
  val pull = rememberPullState { app.isSearching = true }
  val rows = app.shown(state.torrents, prefs.sort, prefs.isSortReversed, categoriesOf(app))

  ListBackHandlers(app, app.pages.none { !hasPanes || !it.startsWith("transfer/") })

  // Dragging works on a copy of the order, which the engine hears about when it's let go.
  var dragged by remember { mutableStateOf<List<String>?>(null) }
  val canReorder = prefs.sort == SortKey.queue && !prefs.isSortReversed && !app.isSearching && app.filter == Filter.Kind.All && !app.isSelecting
  val reorder = rememberReorderState(list, { it in state.torrents.map(Torrent::id) }, { from, over ->
    val order = (dragged ?: rows.map { it.id }).toMutableList()
    val target = order.indexOf(over)
    order.remove(from)
    order.add(target.coerceIn(0, order.size), from as String)
    dragged = order
  }) { key ->
    dragged?.let { app.transfers.moveInQueue(listOf(key as String), it.indexOf(key)) }
    dragged = null
  }
  val shown = dragged?.let { order -> rows.sortedBy { order.indexOf(it.id) } } ?: rows

  val half = if (fold == null) shown.size else shown.size / 2
  val selects = @Composable { which: LazyListState ->
    Modifier.selectsWithTwoFingers(which, haptics, { app.selectionBefore = app.selection }) { keys -> app.selection = app.selectionBefore + keys.filterIsInstance<String>().filter { it.length > 8 } }
  }
  val spacing = Arrangement.spacedBy(if (settings.compactRows) 4.dp else 8.dp)
  val card = @Composable { torrent: Torrent, place: Modifier, isMovable: Boolean ->
    val id = torrent.id
    SwipeRow(option(prefs.swipeRight, torrent, app), option(prefs.swipeLeft, torrent, app), RoundedCornerShape(24.dp), place, !app.isSelecting) {
      TransferCard(
        torrent, id in app.selection, app.isSelecting, settings.compactRows,
        CardActions(
          open = { if (app.isSelecting) {
            haptics.select()
            app.toggle(id)
          } else if (hasPanes) app.openBeside("transfer/$id", canClose = true) else app.open("transfer/$id") },
          hold = { app.toggle(id) }, toggle = { app.transfers.togglePause(listOf(id)) }, remove = { app.requestRemoval(setOf(id)) }),
        Modifier.opensInto("transfer/$id"),
        if (!isMovable) null else {
          {
            Icon(
              painterResource(R.drawable.ic_drag), stringResource(R.string.drag_to_reorder), // Reaches to the edge of the card, for a finger that isn't aimed.
              Modifier.dragHandle(reorder, id).padding(start = 8.dp, end = 16.dp, top = 12.dp, bottom = 12.dp).size(24.dp),
              MaterialTheme.colorScheme.outline)
          }
        })
    }
  }

  Split({
    SidePage { padding ->
      LazyColumn(Modifier.fillMaxSize().then(selects(second)), second, roomAround(padding, padding.calculateTopPadding() + sideTop), verticalArrangement = spacing) {
        if (state.hasLoaded && shown.isEmpty()) item("empty") { NoTransfers(app, state, pickTorrent, Modifier.fillParentMaxSize()) }
        items(shown.drop(half), { it.id }, { "transfer" }) { torrent -> card(torrent, Modifier.animateItem(), false) }
      }
    }
  }) { PageFrame(
    stringResource(R.string.transfers), subtitle(app, state),
    actions = {
      if (openSidebar != null) ActionIcon(R.drawable.ic_line_sidebar, stringResource(R.string.show_sidebar), act = openSidebar)
      ActionIcon(R.drawable.ic_search, stringResource(R.string.search_transfers)) { app.isSearching = !app.isSearching }
      ActionIcon(R.drawable.ic_sort, stringResource(R.string.sort_by)) { app.sheet = SheetContent.Sort }
      ActionIcon(R.drawable.ic_filter, stringResource(R.string.filters), color = if (app.filter == Filter.Kind.All) MaterialTheme.colorScheme.onSurfaceVariant else MaterialTheme.colorScheme.primary) { app.sheet = SheetContent.Filters }
      ServerSwitchButton(app)
    },
  ) { padding ->
    Column(Modifier.padding(top = padding.calculateTopPadding()).fillMaxSize()) {
      AnimatedVisibility(app.isSearching, enter = expandVertically() + fadeIn(), exit = shrinkVertically() + fadeOut()) {
        SearchField(app.query, { app.query = it }, stringResource(R.string.search_transfers), Modifier.padding(horizontal = 16.dp + LocalPageSide.current).padding(bottom = 8.dp)) {
          app.isSearching = false
          app.query = ""
        }
      }
      RemoteBanner(app, Modifier.align(Alignment.CenterHorizontally).readable().padding(horizontal = 16.dp, vertical = 4.dp))
      if (state.torrents.isNotEmpty()) FilterChips(app, state)
      Box(Modifier.fillMaxSize().nestedScroll(pull)) {
        if (pull.offset > 0 && !app.isSearching) {
          Row(
            Modifier.align(Alignment.TopCenter).padding(top = 12.dp).graphicsLayer {
              alpha = pull.progress.coerceIn(0f, 1f)
              translationY = pull.offset * 0.4f - 20f
              scaleX = if (pull.isArmed) 1.06f else 1f
              scaleY = scaleX
            },
            Arrangement.spacedBy(8.dp), Alignment.CenterVertically,
          ) {
            Icon(painterResource(R.drawable.ic_search), null, Modifier.size(20.dp), if (pull.isArmed) MaterialTheme.colorScheme.primary else MaterialTheme.colorScheme.outline)
            Text(stringResource(R.string.pull_to_search), color = MaterialTheme.colorScheme.onSurfaceVariant, style = MaterialTheme.typography.labelLarge)
          }
        }
        LazyColumn(
          Modifier.fillMaxSize().graphicsLayer { translationY = pull.offset }.then(selects(list)),
          list, contentPadding = PaddingValues(start = 16.dp, end = 16.dp, top = 4.dp, bottom = 16.dp + padding.calculateBottomPadding() + LocalFloatingSpace.current),
          verticalArrangement = spacing, horizontalAlignment = Alignment.CenterHorizontally,
        ) {
          // It scrolls away with the cards, which a phone on its side has little room for.
          waiting?.reason?.let { reason -> item("notice") { WaitingNotice(app, reason, Modifier.readable().animateItem()) } }
          if (state.hasLoaded && shown.isEmpty() && fold == null) item("empty") { NoTransfers(app, state, pickTorrent, Modifier.fillParentMaxSize()) }
          items(shown.take(half), { it.id }, { "transfer" }) { torrent ->
            // Where the cards go on beside these, the order is changed while a transfer is open there.
            card(torrent, Modifier.readable().then(if (reorder.isLifted(torrent.id)) Modifier else Modifier.animateItem()).reorderable(reorder, torrent.id), canReorder && rows.size > 1 && fold == null)
          }
        }
      }
    }
  } }
}

/** What going back ends in the list. A page that lies over it comes first. */
@Composable
internal fun ListBackHandlers(app: AppModel, isInFront: Boolean = app.pages.isEmpty()) {
  BackHandler(isInFront && app.isSearching) {
    app.isSearching = false
    app.query = ""
  }
  BackHandler(isInFront && app.isSelecting) { app.endSelecting() }
  BackHandler(isInFront && app.filter != Filter.Kind.All && !app.isSearching && !app.isSelecting) { app.filter = Filter.Kind.All }
}

/** A greeting while nothing moves, and the speeds while something does. */
@Composable
private fun subtitle(app: AppModel, state: Transfers): String {
  if (!state.hasLoaded) return ""
  val away = rememberSaveable { app.swirl.finishedWhileAway() }
  val hello = stringResource(greeting(if (Swirl.demoIsForStores) 9 else Calendar.getInstance().get(Calendar.HOUR_OF_DAY)))
  val resources = LocalResources.current
  val downloading = state.torrents.count { it.activity == Activity.downloading }
  return when {
    app.filter is Filter.Label -> (app.filter as Filter.Label).name
    app.filter is Filter.Tracker -> (app.filter as Filter.Tracker).host
    app.filter is Filter.Category -> categoryName((app.filter as Filter.Category).id)
    app.filter is Filter.Kind && app.filter != Filter.Kind.All -> stringResource((app.filter as Filter.Kind).title)
    away > 0 -> resources.getQuantityString(R.plurals.finished_while_away, away, away)
    state.torrents.isEmpty() -> hello
    downloading > 0 -> hello + " · " + resources.getQuantityString(R.plurals.left_to_go, downloading, downloading)
    else -> hello + " · " + pluralStringResource(R.plurals.transfer_count, state.torrents.size, state.torrents.size)
  }
}

@Composable
internal fun option(action: SwipeAction, torrent: Torrent, app: AppModel): SwipeOption? {
  val colors = MaterialTheme.colorScheme
  val status = LocalStatusColors.current
  val ids = setOf(torrent.id)
  val isResting = torrent.activity.isResting
  // What the server that's shown would refuse isn't offered there.
  val controls = shownRight(app) >= RemoteRight.control
  return when (action) {
    SwipeAction.none -> null
    // The iPhone has green for going on, and orange for a break.
    SwipeAction.pauseOrResume -> if (!controls) null else SwipeOption(
      if (isResting) R.drawable.ic_play else R.drawable.ic_pause, if (isMaterial) colors.primary else if (isResting) status.upload else status.warning, colors.onPrimary) { app.transfers.togglePause(ids) }
    SwipeAction.remove -> if (!controls) null else SwipeOption(action.icon, colors.error, colors.onError) { app.requestRemoval(ids) }
    SwipeAction.priority -> if (!controls) null else SwipeOption(action.icon, colors.tertiary, colors.onTertiary) { app.transfers.setPriority(ids, TransferPriority.highest) }
    SwipeAction.select -> SwipeOption(action.icon, colors.secondary, colors.onSecondary) { app.toggle(torrent.id) }
    SwipeAction.share -> SwipeOption(action.icon, if (isMaterial) status.upload else colors.primary, if (isMaterial) colors.surface else colors.onPrimary) { app.shareMagnets(ids) }
  }
}

/** The filters with something in them. All of them, labels and trackers are in the sheet behind the filter button. */
@Composable
private fun FilterChips(app: AppModel, state: Transfers) {
  val haptics = LocalHaptics.current
  val shown = Filter.Kind.entries.map { kind -> kind to state.torrents.count(kind::matches) }.filter { (kind, count) -> kind == Filter.Kind.All || count > 0 || app.filter == kind }
  val categories = categoryFilters(app, state.torrents)
  val list = rememberLazyListState()
  LaunchedEffect(app.filter) { list.animateScrollToItem(shown.indexOfFirst { it.first == app.filter }.coerceAtLeast(0), -48) }
  LazyRow(Modifier.fillMaxWidth(), list, PaddingValues(horizontal = 16.dp + LocalPageSide.current), horizontalArrangement = Arrangement.spacedBy(8.dp)) {
    val own = app.filter
    if (own is Filter.Label || own is Filter.Tracker) item("own") {
      FilterChip(
        true, { app.filter = Filter.Kind.All }, { Text(if (own is Filter.Label) own.name else (own as Filter.Tracker).host) },
        leadingIcon = { Icon(painterResource(if (own is Filter.Label) R.drawable.ic_label else R.drawable.ic_tracker), null, Modifier.size(18.dp)) },
        trailingIcon = { Icon(painterResource(R.drawable.ic_close), stringResource(R.string.clear), Modifier.size(18.dp)) }, shape = MaterialTheme.shapes.large)
    }
    items(shown, { it.first }) { (kind, count) ->
      FilterChip(
        app.filter == kind,
        {
          haptics.select()
          app.filter = if (app.filter == kind) Filter.Kind.All else kind
        },
        { Text("${stringResource(kind.title)}  ${Format.number(count)}") }, Modifier.animateItem(), shape = MaterialTheme.shapes.large,
        leadingIcon = { Icon(painterResource(kind.icon), null, Modifier.size(18.dp)) })
    }
    items(categories, { "category " + it.first.id }) { (category, count) -> CategoryChip(app, category, count, Modifier.animateItem()) }
  }
}

@Composable
private fun NoTransfers(app: AppModel, state: Transfers, pickTorrent: () -> Unit, modifier: Modifier) {
  Box(modifier, Alignment.Center) {
    if (state.torrents.isEmpty()) {
      Empty(
        stringResource(R.string.no_transfers), stringResource(R.string.no_transfers_detail), Modifier.padding(bottom = 80.dp),
        picture = { LayeredArrow(76.dp, Modifier.padding(bottom = 8.dp).opensInto("film")) }) {
        FilledTonalButton(pickTorrent) { IconAndText(R.drawable.ic_note_add, stringResource(R.string.open_torrent)) }
        FilledTonalButton({ app.sheet = SheetContent.Magnet() }) { IconAndText(R.drawable.ic_add_link, stringResource(R.string.add_magnet_dots)) }
        FilledTonalButton({ app.downloadMedia() }) { IconAndText(R.drawable.ic_arrow_circle_down, stringResource(R.string.download_from_link)) }
      }
    } else if (app.isSearching && app.query.isNotBlank()) {
      Empty(stringResource(R.string.no_results), stringResource(R.string.no_results_detail, app.query.trim()), icon = R.drawable.ic_search)
    } else {
      val name = when (val filter = app.filter) {
        is Filter.Kind -> stringResource(filter.title)
        is Filter.Label -> filter.name
        is Filter.Tracker -> filter.host
        is Filter.Category -> categoryName(filter.id)
      }
      Empty(stringResource(R.string.no_filter, name), stringResource(R.string.no_filter_detail), icon = R.drawable.ic_inbox)
    }
  }
}

@Composable
fun IconAndText(icon: Int, text: String) {
  Icon(painterResource(icon), null, Modifier.size(20.dp))
  Text(text, Modifier.padding(start = 8.dp))
}
