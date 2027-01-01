package app.bitrig.swirl.ui.transfers

import androidx.activity.compose.BackHandler
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.interaction.collectIsDraggedAsState
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.LazyListState
import androidx.compose.foundation.lazy.LazyRow
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.material3.minimumInteractiveComponentSize
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.input.nestedscroll.nestedScroll
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalFocusManager
import androidx.compose.ui.platform.LocalLayoutDirection
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.res.pluralStringResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.CustomAccessibilityAction
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import app.bitrig.swirl.R
import app.bitrig.swirl.engine.Torrent
import app.bitrig.swirl.feel.LocalHaptics
import app.bitrig.swirl.feel.SwipeRow
import app.bitrig.swirl.feel.dragHandle
import app.bitrig.swirl.feel.opensInto
import app.bitrig.swirl.feel.rememberPullState
import app.bitrig.swirl.feel.rememberReorderState
import app.bitrig.swirl.feel.reorderable
import app.bitrig.swirl.feel.selectsWithTwoFingers
import app.bitrig.swirl.feel.sinks
import app.bitrig.swirl.service.Background
import app.bitrig.swirl.store.EngineSettings
import app.bitrig.swirl.store.SortKey
import app.bitrig.swirl.store.Transfers
import app.bitrig.swirl.system.Format
import app.bitrig.swirl.ui.AppModel
import app.bitrig.swirl.ui.Filter
import app.bitrig.swirl.ui.SheetContent
import app.bitrig.swirl.ui.add.Chevron
import app.bitrig.swirl.ui.add.FindField
import app.bitrig.swirl.ui.add.MenuItem
import app.bitrig.swirl.ui.add.MenuLine
import app.bitrig.swirl.ui.add.MoreIcon
import app.bitrig.swirl.ui.add.WidePage
import app.bitrig.swirl.ui.add.captionStyle
import app.bitrig.swirl.ui.add.roomAround
import app.bitrig.swirl.ui.add.takes
import app.bitrig.swirl.ui.add.touchCard
import app.bitrig.swirl.ui.categories.categoriesOf
import app.bitrig.swirl.ui.categories.categoryFilters
import app.bitrig.swirl.ui.categories.categoryName
import app.bitrig.swirl.ui.parts.ActionIcon
import app.bitrig.swirl.ui.parts.Centered
import app.bitrig.swirl.ui.parts.DropdownMenu
import app.bitrig.swirl.ui.parts.Empty
import app.bitrig.swirl.ui.parts.FilledIconButton
import app.bitrig.swirl.ui.parts.FilterChip
import app.bitrig.swirl.ui.parts.IconButton
import app.bitrig.swirl.ui.parts.LayeredArrow
import app.bitrig.swirl.ui.parts.LocalFloatingSpace
import app.bitrig.swirl.ui.parts.card
import app.bitrig.swirl.ui.parts.floats
import app.bitrig.swirl.ui.remote.RemoteBanner
import app.bitrig.swirl.ui.remote.ServerSwitchButton
import app.bitrig.swirl.ui.settings.isServerShown
import app.bitrig.swirl.ui.shell.LocalSides
import app.bitrig.swirl.ui.shell.SidePage
import app.bitrig.swirl.ui.shell.Split
import app.bitrig.swirl.ui.shell.sideTop
import app.bitrig.swirl.ui.theme.LocalTones
import app.bitrig.swirl.ui.theme.isTinyWindow
import app.bitrig.swirl.ui.title

/** What the bars around the list have to know about it. */
class ListMode {
  /** Whether the queue is being put into another order. */
  var isReordering by mutableStateOf(false)
}

/** In the selection it keeps choosing going while nothing is chosen, as after Select in the menu. */
private const val NOBODY = ""

/** The transfers that are chosen. */
val AppModel.chosen: Set<String> get() = selection - NOBODY

fun AppModel.startSelecting(first: String? = null) { selection = setOfNotNull(NOBODY, first) }

/** The icons of the filters as lines, the way the iPhone has them. */
val Filter.Kind.sign: Int
  get() = when (this) {
    Filter.Kind.All -> R.drawable.ic_line_tray
    Filter.Kind.Completed -> R.drawable.ic_line_check_circle
    Filter.Kind.Active -> R.drawable.ic_line_bolt
    Filter.Kind.Paused -> R.drawable.ic_line_pause_circle
    Filter.Kind.Errors -> R.drawable.ic_line_warning
    Filter.Kind.Downloading, Filter.Kind.Seeding, Filter.Kind.Queued, Filter.Kind.Checking -> icon
  }

/** What a filter is called above the list. */
@Composable
fun name(filter: Filter): String = when (filter) {
  is Filter.Kind -> stringResource(filter.title)
  is Filter.Label -> filter.name
  is Filter.Tracker -> filter.host
  is Filter.Category -> categoryName(filter.id)
}

/**
 * The transfers in Swirl's own look: iOS/App/Transfers/TransfersScreen.swift.
 * @param isWide Whether the filters are in the sidebar, as on an iPad.
 * @param hasPanes Whether a transfer opens beside the list instead of over it.
 * @param openSidebar Opens the sidebar of a foldable that has room for one.
 */
@Composable
fun AppleTransfers(app: AppModel, mode: ListMode, isWide: Boolean, hasPanes: Boolean, openSidebar: (() -> Unit)?, pickTorrent: () -> Unit) {
  val state by app.transfers.state.collectAsStateWithLifecycle()
  val media by app.swirl.media.items.collectAsStateWithLifecycle()
  val prefs by app.swirl.prefs.state.collectAsStateWithLifecycle()
  val settings by app.settings.state.collectAsStateWithLifecycle()
  val context = LocalContext.current
  val waiting by remember(context) { Background.conditions(context).waiting }.collectAsStateWithLifecycle()
  val isServer = isServerShown(app)
  val haptics = LocalHaptics.current
  val focus = LocalFocusManager.current
  val list = rememberLazyListState()
  // On both sides of a fold, the cards go on on the other one.
  val fold = LocalSides.current
  val second = rememberLazyListState()
  // Pulling the list down goes to the search field at its top.
  val search = remember { FocusRequester() }
  // Outside a flip phone the transfers come first, and the field only comes with the pull.
  val isTiny by rememberUpdatedState(isTinyWindow)
  var isLooking by rememberSaveable { mutableStateOf(false) }
  val pull = rememberPullState { if (isTiny && !isLooking) isLooking = true else search.requestFocus() }
  LaunchedEffect(isLooking) {
    if (!isLooking || !isTiny) return@LaunchedEffect
    list.scrollToItem(0)
    search.requestFocus()
  }
  val moving = remember(state, media) { Moving.of(state, media) }
  var finished by rememberSaveable { mutableIntStateOf(app.swirl.finishedWhileAway()) }
  val rows = app.shown(state.torrents, prefs.sort, prefs.isSortReversed, categoriesOf(app))

  ListBackHandlers(app, app.pages.none { !hasPanes || !it.startsWith("transfer/") })
  BackHandler(mode.isReordering) { mode.isReordering = false }
  LaunchedEffect(prefs.sort) { if (prefs.sort != SortKey.queue) mode.isReordering = false }
  DisposableEffect(mode) { onDispose { mode.isReordering = false } }
  // The queue begins with what's first in it.
  LaunchedEffect(mode.isReordering) { if (mode.isReordering) list.scrollToItem(0) }
  // Moving the list puts the keyboard away.
  val isMoved by list.interactionSource.collectIsDraggedAsState()
  LaunchedEffect(isMoved) { if (isMoved) focus.clearFocus() }

  // Dragging works on a copy of the order, which the engine hears about when it's let go.
  var dragged by remember { mutableStateOf<List<String>?>(null) }
  val reorder = rememberReorderState(list, { key -> state.torrents.any { it.id == key } }, { from, over ->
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
  val isEmpty = state.hasLoaded && state.torrents.isEmpty()
  val isCompact = settings.compactRows || mode.isReordering
  val title = when {
    app.isSelecting -> app.chosen.size.let { pluralStringResource(R.plurals.selected_count, it, it) }
    mode.isReordering -> stringResource(R.string.queue)
    app.filter == Filter.Kind.All -> stringResource(R.string.transfers)
    else -> name(app.filter)
  }

  fun touch(id: String) {
    val page = "transfer/$id"
    when {
      app.isSelecting -> {
        haptics.select()
        app.toggle(id)
      }
      hasPanes -> app.openBeside(page, canClose = true)
      else -> app.open(page)
    }
  }
  val half = if (fold == null || mode.isReordering) shown.size else shown.size / 2
  val selects = @Composable { which: LazyListState ->
    Modifier.selectsWithTwoFingers(which, haptics, {
      if (!app.isSelecting) app.startSelecting()
      app.selectionBefore = app.selection
    }) { keys -> app.selection = app.selectionBefore + keys.filterIsInstance<String>().filter { it.length > 8 } }
  }
  val card = @Composable { index: Int, torrent: Torrent, place: Modifier ->
    val id = torrent.id
    val actions = CardActions(
      open = { touch(id) }, hold = { if (app.isSelecting) app.toggle(id) else app.startSelecting(id) }, toggle = { app.transfers.togglePause(listOf(id)) },
      remove = { app.requestRemoval(setOf(id)) })
    if (mode.isReordering) {
      val isHeld = reorder.isLifted(id)
      AppleCard(torrent, true, actions, place.reorderable(reorder, id), CardMode.Ordering(index + 1, isHeld), spoken = moves(app, id, index, shown.size)) {
        Box(Modifier.dragHandle(reorder, id).size(58.dp), Alignment.Center) {
          Icon(painterResource(R.drawable.ic_line_handle), stringResource(R.string.drag_to_reorder), Modifier.size(24.dp), if (isHeld) MaterialTheme.colorScheme.primary else MaterialTheme.colorScheme.outline)
        }
      }
    } else SwipeRow(option(prefs.swipeRight, torrent, app), option(prefs.swipeLeft, torrent, app), RoundedCornerShape(if (isCompact) 18.dp else 24.dp), place, !app.isSelecting) {
      AppleCard(
        torrent, isCompact, actions, Modifier.opensInto("transfer/$id"), if (app.isSelecting) CardMode.Choosing(id in app.selection) else CardMode.Usual,
        isOpen = hasPanes && !app.isSelecting && app.pages.lastOrNull() == "transfer/$id")
    }
  }

  Split({
    SidePage { padding ->
      LazyColumn(Modifier.fillMaxSize().then(selects(second)), second, roomAround(padding, padding.calculateTopPadding() + sideTop), verticalArrangement = Arrangement.spacedBy(if (isCompact) 8.dp else 12.dp)) {
        if (isEmpty) item("beginnings") { Box(Modifier.fillParentMaxSize(), Alignment.Center) { Beginnings(app, pickTorrent) } }
        else if (state.hasLoaded && shown.isEmpty()) item("empty") { Centered { NothingHere(app, Modifier) } }
        itemsIndexed(shown.drop(half), { _, torrent -> torrent.id }, { _, _ -> "transfer" }) { index, torrent -> card(half + index, torrent, Modifier.animateItem()) }
      }
    }
  }) { WidePage(title, { HeaderActions(app, state, rows, mode, openSidebar) }) { padding ->
    val direction = LocalLayoutDirection.current
    val sides = Modifier.padding(start = 16.dp + padding.calculateLeftPadding(direction), end = 16.dp + padding.calculateRightPadding(direction))
    val content = PaddingValues(top = padding.calculateTopPadding() + 4.dp, bottom = 16.dp + padding.calculateBottomPadding() + LocalFloatingSpace.current)
    if (isEmpty) return@WidePage LazyColumn(Modifier.fillMaxSize(), contentPadding = content) {
      // A server that was never reached has no transfers to show either, and this says why.
      if (isServer) item("server") { RemoteBanner(app, sides) }
      if (fold == null) item("beginnings") { Box(Modifier.fillParentMaxSize(if (isServer) 0.8f else 1f).then(sides), Alignment.Center) { Beginnings(app, pickTorrent) } }
    }
    LazyColumn(
      Modifier.fillMaxSize().then(if (mode.isReordering) Modifier else Modifier.nestedScroll(pull).graphicsLayer { translationY = pull.offset }.then(selects(list))),
      list, contentPadding = content, verticalArrangement = Arrangement.spacedBy(if (isCompact) 8.dp else 12.dp),
    ) {
      if (isServer && !mode.isReordering) item("server") { RemoteBanner(app, sides.animateItem()) }
      // There's nothing to look for or filter until the engine has said what there is.
      if (!state.hasLoaded) return@LazyColumn
      if (mode.isReordering) item("hint") {
        Text(stringResource(R.string.queue_hint), sides.fillMaxWidth().padding(horizontal = 4.dp).animateItem(), MaterialTheme.colorScheme.onSurfaceVariant, style = MaterialTheme.typography.bodyMedium)
      } else {
        if (!isTiny || isLooking || app.query.isNotEmpty()) item("search") {
          FindField(app.query, {
            app.query = it
            app.isSearching = it.isNotEmpty()
          }, stringResource(R.string.search_transfers), sides.focusRequester(search))
        }
        waiting?.reason?.let { reason -> item("notice") { WaitingNotice(app, reason, sides.animateItem()) } }
        if (!isTiny && !app.isSearching && !app.isSelecting && app.filter == Filter.Kind.All) item("greeting") { Greeting(moving, finished, sides.animateItem()) { finished = 0 } }
        // An iPad has them all in its sidebar.
        if (!isWide) item("filters") { FilterBar(app, state, padding.calculateLeftPadding(direction), Modifier.animateItem()) }
      }
      if (shown.isEmpty() && fold == null) item("empty") { Centered(if (isWide) 116.dp else 172.dp) { NothingHere(app, sides) } }
      itemsIndexed(shown.take(half), { _, torrent -> torrent.id }, { _, _ -> if (mode.isReordering) "place" else "transfer" }) { index, torrent ->
        card(index, torrent, sides.then(if (reorder.isLifted(torrent.id)) Modifier else Modifier.animateItem()))
      }
    }
  } }
}

/** Another place in the queue, for those who can't drag. */
@Composable
private fun moves(app: AppModel, id: String, index: Int, count: Int): List<CustomAccessibilityAction> {
  fun move(name: String, to: Int) = CustomAccessibilityAction(name) {
    app.transfers.moveInQueue(listOf(id), to)
    true
  }
  return listOfNotNull(
    move(stringResource(R.string.move_up), index - 1).takeIf { index > 0 }, move(stringResource(R.string.move_down), index + 1).takeIf { index < count - 1 },
    move(stringResource(R.string.move_to_top), 0), move(stringResource(R.string.move_to_bottom), count - 1))
}

// Beside the title

@Composable
private fun HeaderActions(app: AppModel, state: Transfers, rows: List<Torrent>, mode: ListMode, openSidebar: (() -> Unit)?) {
  val settings by app.settings.state.collectAsStateWithLifecycle()
  val haptics = LocalHaptics.current
  // As far from the edge as the cards.
  Row(Modifier.padding(end = 10.dp), Arrangement.spacedBy(8.dp), Alignment.CenterVertically) {
    if (!app.isSelecting) ServerSwitchButton(app)
    if (app.isSelecting) {
      val all = rows.map { it.id }.toSet()
      val hasAll = app.chosen == all
      HeaderPill(stringResource(if (hasAll) R.string.select_none else R.string.select_all)) {
        haptics.select()
        app.startSelecting()
        if (!hasAll) app.selection += all
      }
      FilledIconButton({ app.endSelecting() }) { Icon(painterResource(R.drawable.ic_check), stringResource(R.string.done), Modifier.size(24.dp)) }
    } else if (mode.isReordering) {
      FilledIconButton({ mode.isReordering = false }) { Icon(painterResource(R.drawable.ic_check), stringResource(R.string.done), Modifier.size(24.dp)) }
    } else {
      if (openSidebar != null) ActionIcon(R.drawable.ic_line_sidebar, stringResource(R.string.show_sidebar), act = openSidebar)
      val isSlow = settings.alternativeSpeedsEnabled
      val now = stringResource(if (isSlow) R.string.on else R.string.off)
      ActionIcon(
        if (isSlow) R.drawable.ic_turtle_fill else R.drawable.ic_turtle, stringResource(R.string.alternative_limits), Modifier.semantics { stateDescription = now },
        color = if (isSlow) MaterialTheme.colorScheme.primary else MaterialTheme.colorScheme.onSurface, size = 30.dp) {
        haptics.switched(!isSlow)
        app.settings.toggleAlternativeSpeeds()
      }
      More(app, state, mode)
    }
  }
}

/** Words on the same glass as the round buttons. */
@Composable
private fun HeaderPill(text: String, act: () -> Unit) {
  val interaction = remember { MutableInteractionSource() }
  Box(
    Modifier.minimumInteractiveComponentSize().sinks(interaction, 0.94f).heightIn(min = 44.dp).floats(CircleShape).clip(CircleShape).clickable(interaction, null, role = Role.Button, onClick = act)
      .padding(horizontal = 16.dp, vertical = 8.dp), Alignment.Center,
  ) { Text(text, style = MaterialTheme.typography.bodyLarge.copy(fontWeight = FontWeight.Medium), maxLines = 1) }
}

/** Everything about the whole list. */
@Composable
private fun More(app: AppModel, state: Transfers, mode: ListMode) {
  val media by app.swirl.media.items.collectAsStateWithLifecycle()
  val prefs by app.swirl.prefs.state.collectAsStateWithLifecycle()
  val settings by app.settings.state.collectAsStateWithLifecycle()
  val haptics = LocalHaptics.current
  var isOpen by remember { mutableStateOf(false) }
  var isSorting by remember { mutableStateOf(false) }
  val close = { isOpen = false }

  Box {
    IconButton({
      isSorting = false
      isOpen = true
    }) { MoreIcon(MaterialTheme.colorScheme.onSurface) }
    DropdownMenu(isOpen, close) {
      if (isSorting) {
        MenuBack(stringResource(R.string.sort_by)) { isSorting = false }
        SortKey.entries.forEach { key ->
          MenuItem(sortIcon(key), stringResource(key.title), prefs.sort == key) {
            if (prefs.sort != key) haptics.select()
            app.swirl.prefs.update { copy(sort = key) }
            close()
          }
        }
        MenuLine()
        MenuItem(R.drawable.ic_swap, stringResource(R.string.reverse_order), prefs.isSortReversed) {
          haptics.switched(!prefs.isSortReversed)
          app.swirl.prefs.update { copy(isSortReversed = !isSortReversed) }
          close()
        }
      } else {
        MenuButtons(
          MenuButton(R.drawable.ic_pause, stringResource(R.string.pause_all), canPauseAny(state, media)) {
            close()
            app.transfers.pauseAll()
          },
          MenuButton(R.drawable.ic_play, stringResource(R.string.resume_all), canResumeAny(state, media)) {
            close()
            app.transfers.resumeAll()
          })
        MenuLine()
        MenuItem(R.drawable.ic_line_check_circle, stringResource(R.string.select), isEnabled = state.torrents.isNotEmpty()) {
          close()
          app.startSelecting()
        }
        MenuItem(R.drawable.ic_queue, stringResource(R.string.queue_order), isEnabled = state.torrents.size > 1) {
          close()
          app.swirl.prefs.update { copy(sort = SortKey.queue, isSortReversed = false) }
          app.filter = Filter.Kind.All
          app.query = ""
          app.isSearching = false
          mode.isReordering = true
        }
        MenuItem(R.drawable.ic_filter, stringResource(R.string.filters)) {
          close()
          app.sheet = SheetContent.Filters
        }
        MenuLine()
        MenuFolder(R.drawable.ic_sort, stringResource(R.string.sort_by), stringResource(prefs.sort.title)) { isSorting = true }
        MenuItem(R.drawable.ic_rows, stringResource(R.string.compact_list), settings.compactRows) {
          haptics.switched(!settings.compactRows)
          app.settings.set(EngineSettings::compactRows, !settings.compactRows)
          close()
        }
        MenuLine()
        MenuItem(R.drawable.ic_help, stringResource(R.string.swirl_help)) {
          close()
          app.open("settings/help")
        }
      }
    }
  }
}

// Above the cards

/** The filters that have something in them, one touch away. Everything else is in the sheet at the end. */
@Composable
private fun FilterBar(app: AppModel, state: Transfers, inset: Dp, modifier: Modifier) {
  val haptics = LocalHaptics.current
  val kinds: List<Filter> = Filter.Kind.entries.filter { it == Filter.Kind.All || state.torrents.any(it::matches) } +
    categoryFilters(app, state.torrents).map { Filter.Category(it.first.id) }
  val shown = if (app.filter in kinds) kinds else kinds.take(1) + app.filter + kinds.drop(1)
  val list = rememberLazyListState()
  LaunchedEffect(app.filter) { list.animateScrollToItem(shown.indexOf(app.filter).coerceAtLeast(0), -96) }
  LazyRow(modifier.fillMaxWidth().takes(44.dp), list, PaddingValues(horizontal = 16.dp + inset), horizontalArrangement = Arrangement.spacedBy(8.dp), verticalAlignment = Alignment.CenterVertically) {
    items(shown, { it.toString() }) { filter ->
      val isOn = app.filter == filter
      FilterChip(
        isOn,
        {
          if (!isOn) haptics.select()
          app.filter = filter
        },
        {
          Row(horizontalArrangement = Arrangement.spacedBy(8.dp), verticalAlignment = Alignment.CenterVertically) {
            Text(if (filter == Filter.Kind.All) stringResource(R.string.all_short) else name(filter), maxLines = 1)
            val count = state.torrents.count(filter::matches)
            if (count > 0) Text(
              Format.number(count), color = if (isOn) Color.White.copy(alpha = 0.8f) else MaterialTheme.colorScheme.onSurfaceVariant,
              style = captionStyle.copy(fontWeight = FontWeight.SemiBold))
          }
        }, Modifier.animateItem(), leadingIcon = { Icon(painterResource(sign(filter)), null, Modifier.size(18.dp)) })
    }
    item("sheet") {
      val interaction = remember { MutableInteractionSource() }
      val label = stringResource(R.string.filters)
      Box(
        Modifier.minimumInteractiveComponentSize().sinks(interaction, 0.9f).size(46.dp, 36.dp).background(card, CircleShape).border(0.75.dp, LocalTones.current.hairline, CircleShape)
          .clickable(interaction, null, role = Role.Button) { app.sheet = SheetContent.Filters }.semantics { contentDescription = label }, Alignment.Center,
      ) { Icon(painterResource(R.drawable.ic_filter), null, Modifier.size(20.dp)) }
    }
  }
}

private fun sign(filter: Filter) = when (filter) {
  is Filter.Kind -> filter.sign
  is Filter.Label -> R.drawable.ic_line_tag
  is Filter.Tracker -> R.drawable.ic_tracker
  is Filter.Category -> R.drawable.ic_line_folder
}

// Instead of cards

@Composable
private fun NothingHere(app: AppModel, modifier: Modifier) {
  if (app.isSearching) Empty(stringResource(R.string.no_results), stringResource(R.string.no_results_detail, app.query.trim()), modifier.fillMaxWidth(), R.drawable.ic_search)
  else Empty(stringResource(R.string.no_filter, name(app.filter)), stringResource(R.string.no_filter_detail), modifier.fillMaxWidth(), R.drawable.ic_line_tray)
}

/** Nothing has been added yet: Swirl's mark, and the ways to begin. */
@Composable
private fun Beginnings(app: AppModel, pickTorrent: () -> Unit) {
  Column(Modifier.widthIn(max = 480.dp).padding(bottom = 24.dp), Arrangement.spacedBy(12.dp), Alignment.CenterHorizontally) {
    LayeredArrow(96.dp, Modifier.opensInto("film"))
    Text(stringResource(R.string.no_transfers), Modifier.semantics { heading() }, style = MaterialTheme.typography.headlineSmallEmphasized, textAlign = TextAlign.Center)
    Text(
      stringResource(R.string.no_transfers_detail), Modifier.padding(horizontal = 16.dp).padding(bottom = 12.dp), MaterialTheme.colorScheme.onSurfaceVariant, textAlign = TextAlign.Center,
      style = MaterialTheme.typography.bodyLarge)
    Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
      Way(R.drawable.ic_note_add, stringResource(R.string.open_torrent), pickTorrent)
      Way(R.drawable.ic_add_link, stringResource(R.string.add_magnet_dots)) { app.sheet = SheetContent.Magnet() }
      Way(R.drawable.ic_arrow_circle_down, stringResource(R.string.download_from_link)) { app.downloadMedia() }
    }
  }
}

@Composable
private fun Way(icon: Int, title: String, act: () -> Unit) {
  Row(Modifier.fillMaxWidth().touchCard(RoundedCornerShape(20.dp), act = act).heightIn(min = 58.dp).padding(horizontal = 16.dp, vertical = 8.dp), Arrangement.spacedBy(12.dp), Alignment.CenterVertically) {
    Box(Modifier.width(30.dp), Alignment.Center) { Icon(painterResource(icon), null, Modifier.size(24.dp), MaterialTheme.colorScheme.primary) }
    Text(title, Modifier.weight(1f), style = MaterialTheme.typography.bodyLarge.copy(fontWeight = FontWeight.Medium))
    Chevron()
  }
}
