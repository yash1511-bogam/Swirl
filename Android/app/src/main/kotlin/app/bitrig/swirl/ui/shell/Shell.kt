package app.bitrig.swirl.ui.shell

import androidx.activity.compose.BackHandler
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.animation.AnimatedContent
import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.core.Animatable
import androidx.compose.animation.core.animateDpAsState
import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.animation.expandHorizontally
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.shrinkHorizontally
import androidx.compose.animation.slideInHorizontally
import androidx.compose.animation.slideInVertically
import androidx.compose.animation.slideOutHorizontally
import androidx.compose.animation.slideOutVertically
import androidx.compose.animation.togetherWith
import androidx.compose.foundation.background
import androidx.compose.foundation.gestures.detectTapGestures
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.WindowInsetsSides
import androidx.compose.foundation.layout.asPaddingValues
import androidx.compose.foundation.layout.calculateEndPadding
import androidx.compose.foundation.layout.calculateStartPadding
import androidx.compose.foundation.layout.consumeWindowInsets
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.ime
import androidx.compose.foundation.layout.navigationBars
import androidx.compose.foundation.layout.only
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawing
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.windowInsetsPadding
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Snackbar
import androidx.compose.material3.SnackbarData
import androidx.compose.material3.SnackbarHost
import androidx.compose.material3.SnackbarHostState
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.Immutable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.compositionLocalOf
import androidx.compose.runtime.derivedStateOf
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.movableContentOf
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.saveable.rememberSaveableStateHolder
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clipToBounds
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.layout.layout
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalLayoutDirection
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.LayoutDirection
import androidx.compose.ui.unit.dp
import androidx.compose.ui.zIndex
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.lifecycle.viewmodel.compose.viewModel
import app.bitrig.swirl.R
import app.bitrig.swirl.engine.MediaItem
import app.bitrig.swirl.feel.LocalReduceMotion
import app.bitrig.swirl.feel.PageStack
import app.bitrig.swirl.feel.Pushable
import app.bitrig.swirl.feel.Springs
import app.bitrig.swirl.glass.Backdrop
import app.bitrig.swirl.glass.backdropSource
import app.bitrig.swirl.glass.rememberBackdrop
import app.bitrig.swirl.store.Tab
import app.bitrig.swirl.store.Transfers
import app.bitrig.swirl.ui.AppModel
import app.bitrig.swirl.ui.categories.BatchNews
import app.bitrig.swirl.ui.Filter
import app.bitrig.swirl.ui.PageContent
import app.bitrig.swirl.ui.SheetContent
import app.bitrig.swirl.ui.cloud.CloudPage
import app.bitrig.swirl.ui.feeds.FeedsPage
import app.bitrig.swirl.ui.media.ComposerModel
import app.bitrig.swirl.ui.media.MediaPage
import app.bitrig.swirl.ui.parts.Empty
import app.bitrig.swirl.ui.parts.LocalFloatingSpace
import app.bitrig.swirl.ui.parts.canvas
import app.bitrig.swirl.ui.parts.card
import app.bitrig.swirl.ui.parts.floats
import app.bitrig.swirl.ui.parts.readableWidth
import app.bitrig.swirl.ui.settings.SettingsPage
import app.bitrig.swirl.ui.theme.LocalFolds
import app.bitrig.swirl.ui.theme.isFoldable
import app.bitrig.swirl.ui.theme.isHandAtEnd
import app.bitrig.swirl.ui.theme.isMaterial
import app.bitrig.swirl.ui.theme.isTinyWindow
import app.bitrig.swirl.ui.transfers.AppleTransfers
import app.bitrig.swirl.ui.transfers.ListMode
import app.bitrig.swirl.ui.transfers.Moving
import app.bitrig.swirl.ui.transfers.TransfersPage
import kotlinx.coroutines.delay

/** Where a transfer's buttons are, and what's above its page, when it's on one side of a foldable. */
@Immutable
data class Seat(val isBelow: Boolean = false, val start: Dp = 0.dp, val end: Dp = 0.dp, val lift: Dp = 0.dp)

val LocalSeat = compositionLocalOf { Seat() }

/** What the sections have to know about what's around them. */
private data class Around(val mode: ListMode, val isWide: Boolean, val hasPanes: Boolean, val beside: String?, val pick: () -> Unit, val openSidebar: (() -> Unit)?)

private typealias TabContent = @Composable (Around) -> Unit

/**
 * @param elsewhere The page that's beside these.
 * @param top What they leave above them for the tabs of a tablet.
 */
private typealias Pages = @Composable (pages: List<String>, elsewhere: String?, top: Dp, below: @Composable () -> Unit) -> Unit

/** Open pages take everything they have along when they move, as when the device is folded: how far they were scrolled, and what was typed. */
private class OpenPages(private val app: AppModel) {
  private val all = mutableMapOf<String, @Composable (Boolean) -> Unit>()

  operator fun get(page: String) = all.getOrPut(page) { movableContentOf { isBeside: Boolean -> PageContent(app, page, app::back, isBeside) } }
}

@Composable
fun Shell(app: AppModel) {
  val pickTorrent = rememberLauncherForActivityResult(ActivityResultContracts.OpenMultipleDocuments()) { files -> files.forEach(app::open) }
  val pick = {
    // Many providers don't know the type of torrent files, so anything can be picked.
    pickTorrent.launch(arrayOf("application/x-bittorrent", "application/octet-stream", "*/*"))
  }
  val isFoldable = isFoldable
  BoxWithConstraints(Modifier.fillMaxSize().background(canvas)) {
    // Android's own design has a rail on a tablet, or a sidebar. Everything else is where it is in Swirl's own look.
    val isTablet = isMaterial && !isFoldable && maxWidth >= 600.dp && maxHeight >= 500.dp
    // Open pages and the sections keep everything they have when the device is folded, or the look is changed on a phone. The two
    // looks of a tablet are laid out too differently for that: pages that moved from one to the other while others were still
    // opening or closing ended the app, so each has its own.
    key(isTablet) {
      val open = remember(app) { OpenPages(app) }
      val tabs = remember(app) { movableContentOf { around: Around -> TabPages(app, around) } }
      val stack = remember(app) {
        movableContentOf { pages: List<String>, elsewhere: String?, top: Dp, below: @Composable () -> Unit ->
          PageStack(pages, elsewhere, app::back, below = below) { page -> Box(Modifier.fillMaxSize().background(canvas).padding(top = if (page.startsWith(TRANSFER)) 0.dp else top)) { open[page](false) } }
        }
      }
      if (isTablet) MaterialTablet(app, stack, tabs, maxWidth, pick) else FullShell(app, stack, tabs, open, maxWidth, maxHeight, pick)
    }
    Dialogs(app)
  }
}

/** Android's own design on a tablet: a rail on small ones, and a sidebar beside two panes on large ones. */
@Composable
private fun MaterialTablet(app: AppModel, stack: Pages, tabs: TabContent, width: Dp, pick: () -> Unit) {
  val hasSidebar = width >= 1040.dp
  Row(Modifier.fillMaxSize()) {
    if (hasSidebar) Sidebar(app, choices(app, pick)) else Rail(app, choices(app, pick))
    val hasPanes = app.tab == Tab.transfers && width - (if (hasSidebar) 276.dp else 96.dp) >= 740.dp
    val start = WindowInsets.safeDrawing.only(WindowInsetsSides.Start)
    Box(Modifier.weight(1f).fillMaxHeight().consumeWindowInsets(start).clipToBounds()) {
      if (hasPanes) TwoPanes(app, if (hasSidebar) 440.dp else 390.dp) { TabletSections(app, tabs, pick) }
      else stack(app.pages.toList(), null, 0.dp) { TabletSections(app, tabs, pick) }
    }
  }
}

/**
 * The list, and the chosen transfer beside it.
 * @param width How much the transfer gets.
 */
@Composable
private fun TwoPanes(app: AppModel, width: Dp, list: @Composable () -> Unit) {
  BackHandler(app.pages.isNotEmpty(), app::back)
  Row(Modifier.fillMaxSize()) {
    Box(Modifier.weight(1f).consumeWindowInsets(WindowInsets.safeDrawing.only(WindowInsetsSides.End))) {
      list()
      SideFade(Modifier.align(Alignment.CenterEnd))
    }
    Box(Modifier.width(width).fillMaxHeight().clipToBounds()) {
      val page = app.pages.lastOrNull()
      AnimatedContent(page, transitionSpec = { fadeIn(Springs.medium()) togetherWith fadeOut(Springs.light()) }, label = "detail") { name ->
        if (name != null) PageContent(app, name, app::back, isBeside = true)
        else Box(Modifier.fillMaxSize().background(canvas), Alignment.Center) {
          Empty(stringResource(R.string.no_selection), stringResource(R.string.no_selection_detail), icon = R.drawable.ic_info)
        }
      }
    }
  }
}

/** The current section, with the speeds over it. What adds things is in the rail or the sidebar. */
@Composable
private fun TabletSections(app: AppModel, tabs: TabContent, pick: () -> Unit) {
  val backdrop = rememberBackdrop()
  val state by app.transfers.state.collectAsStateWithLifecycle()
  val media by app.swirl.media.items.collectAsStateWithLifecycle()
  val composer = viewModel<ComposerModel>()
  val moving = remember(state, media) { Moving.of(state, media) }
  val mode = remember { ListMode() }
  val snackbar = remember { SnackbarHostState() }
  LaunchedEffect(Unit) { app.news.collect { snackbar.showSnackbar(it) } }
  val kind = capsule(app, moving).whileComposing(app, composer)
  // Nothing floats over the keyboard, so there's room for what's being searched.
  val isTyping = isTyping()
  val end = barEnd()
  val inset = WindowInsets.navigationBars.asPaddingValues().calculateBottomPadding()
  val floating = if (isTyping || kind == Capsule.None) 0.dp else end + rowHeight - inset + listEnd
  BoxWithConstraints(Modifier.fillMaxSize()) {
    Box(Modifier.fillMaxSize().backdropSource(backdrop, canvas)) {
      CompositionLocalProvider(LocalFloatingSpace provides floating) { tabs(Around(mode, isWide = true, hasPanes = false, beside = null, pick, null)) }
      if (floating > 0.dp) SoftEdge(end + rowHeight, Modifier.align(Alignment.BottomCenter))
    }
    val sides = Modifier.windowInsetsPadding(WindowInsets.safeDrawing.only(WindowInsetsSides.Horizontal))
    Box(Modifier.align(Alignment.BottomCenter).then(sides).padding(bottom = if (isTyping) 0.dp else end + if (floating > 0.dp) rowHeight else 0.dp)) { SnackbarHost(snackbar) { Words(it) } }
    BatchNews(app, Modifier.align(Alignment.BottomCenter).then(sides).padding(bottom = if (isTyping) 0.dp else end + if (floating > 0.dp) rowHeight else 0.dp))
    // The page is as wide as is good to read, and the row begins where the page does.
    val room = (maxWidth - pageMargin * 2).coerceAtMost(readableWidth)
    if (!isTyping) Box(Modifier.align(Alignment.BottomCenter).then(sides).padding(bottom = end).width(room)) {
      Appearing(kind != Capsule.None, Modifier.width(overviewWidth(room))) { SpeedBar(app, last(kind), state, media, moving, composer, backdrop) }
    }
  }
}

@Composable
private fun SpeedBar(app: AppModel, kind: Capsule, state: Transfers, media: List<MediaItem>, moving: Moving, composer: ComposerModel, backdrop: Backdrop) =
  if (kind == Capsule.Download) DownloadBar(composer, backdrop) else OverviewBar(app, kind, state, media, moving, backdrop)

/** The last that was there, for what shouldn't change while it leaves. */
@Composable
private fun last(kind: Capsule): Capsule {
  var last by remember { mutableStateOf(kind) }
  if (kind != Capsule.None) last = kind
  return last
}

/** Whether the keyboard is there. */
@Composable
private fun isTyping(): Boolean {
  val density = LocalDensity.current
  val keyboard = WindowInsets.ime
  val isTyping by remember(keyboard, density) { derivedStateOf { keyboard.getBottom(density) > 0 } }
  return isTyping
}

/** Lists leave 16 at their end by themselves. With this they end where what's under the bars begins to fade. */
private val listEnd = 8.dp

/** What's beside the list of the settings until something is chosen. */
private const val FIRST_PANE = "settings/general"
private const val SETTINGS = "settings/"
private const val BROWSER = "cloud/"

/** Phones, foldables, and tablets in Swirl's own look, the way it is on an iPhone and iPad. The bars lie over everything but a transfer's page, which has its own. */
@Composable
private fun FullShell(app: AppModel, stack: Pages, tabs: TabContent, open: OpenPages, width: Dp, height: Dp, pick: () -> Unit) {
  val folds = LocalFolds.current
  val isFoldable = isFoldable
  val isHandAtEnd = isHandAtEnd
  val direction = LocalLayoutDirection.current
  val safe = WindowInsets.safeDrawing.asPaddingValues()
  val startInset = safe.calculateStartPadding(direction)
  val endInset = safe.calculateEndPadding(direction)
  val canHaveSidebar = plan(width, height, folds, isFoldable, isHandAtEnd).canHaveSidebar
  // Where there's room for it, the sidebar is there, and on a foldable when it's asked for. Elsewhere it comes over the page.
  var hasSidebar by rememberSaveable(canHaveSidebar) { mutableStateOf(canHaveSidebar && !isFoldable) }
  val plan = plan(width, height, folds, isFoldable, isHandAtEnd, hasSidebar, startInset, endInset)
  // It keeps its width while it leaves.
  var side by remember { mutableStateOf(sidebarWidth) }
  if (plan.sidebar > 0.dp) side = plan.sidebar
  val start = WindowInsets.safeDrawing.only(WindowInsetsSides.Start)
  Row(Modifier.fillMaxSize()) {
    AnimatedVisibility(plan.sidebar > 0.dp, enter = expandHorizontally(Springs.medium()) + fadeIn(), exit = shrinkHorizontally(Springs.medium()) + fadeOut()) {
      if (isMaterial) Sidebar(app, null, side) { hasSidebar = false } else AppleSidebar(app, { hasSidebar = false }, side, if (plan.origin > plan.sidebar) foldMargin else pageMargin)
    }
    Box(Modifier.weight(1f).fillMaxHeight().then(if (plan.sidebar > 0.dp) Modifier.consumeWindowInsets(start).padding(start = plan.origin - plan.sidebar) else Modifier).clipToBounds()) {
      FullSections(app, stack, tabs, open, plan, height, startInset, endInset, isFoldable, pick) { hasSidebar = true }
    }
  }
  if (plan.tabs == Tabs.Top && !canHaveSidebar) SidebarOver(app, hasSidebar, side) { hasSidebar = false }
}

/** The sidebar over the page, which waits in the dark meanwhile. */
@Composable
private fun SidebarOver(app: AppModel, isOpen: Boolean, width: Dp, close: () -> Unit) {
  BackHandler(isOpen, close)
  AnimatedVisibility(isOpen, enter = fadeIn(), exit = fadeOut()) {
    Box(Modifier.fillMaxSize().background(Color.Black.copy(alpha = 0.2f)).pointerInput(Unit) { detectTapGestures { close() } })
  }
  AnimatedVisibility(isOpen, enter = slideInHorizontally(Springs.medium()) { -it }, exit = slideOutHorizontally(Springs.medium()) { -it }) {
    AppleSidebar(app, close, width, chose = close)
  }
}

/**
 * The current section with its open pages, and the bars and buttons that float over them.
 * @param tall How tall all of that is.
 */
@Composable
private fun FullSections(
  app: AppModel, stack: Pages, tabs: TabContent, open: OpenPages, plan: Plan, tall: Dp, startInset: Dp, endInset: Dp, isFoldable: Boolean, pick: () -> Unit, openSidebar: () -> Unit,
) {
  val sides = plan.sides
  val isHandAtEnd = isHandAtEnd
  val hasTabsBelow = plan.tabs != Tabs.Top && plan.tabs != Tabs.Sidebar
  val hasTabsAtTop = plan.tabs == Tabs.Top
  val backdrop = rememberBackdrop()
  val state by app.transfers.state.collectAsStateWithLifecycle()
  val media by app.swirl.media.items.collectAsStateWithLifecycle()
  val feeds by app.swirl.feeds.state.collectAsStateWithLifecycle()
  val composer = viewModel<ComposerModel>()
  val moving = remember(state, media) { Moving.of(state, media) }
  val mode = remember { ListMode() }
  val badges = mapOf(Tab.feeds to feeds.unread, Tab.media to media.count { it.isActive })
  var isAdding by remember { mutableStateOf(false) }
  LaunchedEffect(app.sheet, app.pages.size, app.tab) { isAdding = false }

  // What's beside the section. On a fold everything opens on the other side of it, except for a folder in the cloud, which has something for both.
  val hasPanes = sides != null && app.tab == Tab.transfers
  val hasPanesInSettings = sides != null && isFoldable && app.tab == Tab.settings
  fun opensBeside(page: String) = when {
    page.startsWith(TRANSFER) -> hasPanes
    page.startsWith(BROWSER) -> false
    else -> sides?.isOnFold == true || hasPanesInSettings
  }
  val chosen = app.pages.lastOrNull()?.takeIf(::opensBeside)
  val beside = when {
    chosen?.startsWith(TRANSFER) == true -> chosen.takeIf { !app.isSelecting && !mode.isReordering }
    chosen != null -> chosen
    else -> FIRST_PANE.takeIf { hasPanesInSettings && app.pages.isEmpty() }
  }
  val pages = app.pages.filterNot { opensBeside(it) || (sides == null && it == app.byItself) }
  val hasOpen = beside?.startsWith(TRANSFER) == true
  OpensFirst(app, mode, sides, state.torrents.isNotEmpty())

  val isCovered = pages.lastOrNull()?.startsWith(TRANSFER) == true
  // With a transfer below the list, its buttons are in the row with the sections.
  val isShared = hasOpen && (plan.tabs == Tabs.Bar || plan.tabs == Tabs.Row)
  // On an iPhone it's only where something can be added, and not where the page itself is about that.
  val hasAddButton = pages.isEmpty() && !isShared && when (app.tab) {
    Tab.transfers -> state.torrents.isNotEmpty() && !app.isSelecting && !mode.isReordering
    Tab.media -> !composer.isComposing
    Tab.feeds -> feeds.feeds.isNotEmpty()
    else -> false
  }
  // On the outside of a flip phone there's one row of bars, so that there's a page to see. The page itself says how it's going.
  val isTiny = isTinyWindow
  val kind = capsule(app, moving).whileComposing(app, composer).takeIf { !isTiny || it == Capsule.Actions } ?: Capsule.None
  val hasOverview = kind != Capsule.None && !isShared

  // Nothing floats over the keyboard, so there's room for what's being searched.
  val isTyping = isTyping()
  val end = barEnd()
  val inset = WindowInsets.navigationBars.asPaddingValues().calculateBottomPadding()
  // Opened pages and the settings are as wide as is good to read, in the middle. The row begins where they do.
  val isNarrow = pages.lastOrNull()?.let { !it.startsWith(BROWSER) } ?: (app.tab == Tab.settings)
  val narrowed = if (!hasTabsBelow && isNarrow) ((plan.wide - (if (plan.sidebar > 0.dp) 0.dp else startInset) - endInset - pageMargin * 2 - readableWidth) / 2).coerceAtLeast(0.dp) else 0.dp
  val bars = bars(plan, isHandAtEnd, end, hasOverview, hasAddButton, hasOpen, isTiny, narrowed, startInset, endInset, kind == Capsule.Download)
  val room = if (isTyping) 0.dp else bars.top - inset + listEnd
  val top = if (hasTabsAtTop) topTabsRoom else 0.dp
  val topInset = WindowInsets.safeDrawing.asPaddingValues().calculateTopPadding()
  val hasBars = !isTyping && !isCovered
  // What's above the bars follows them when one comes or goes.
  val reach by animateDpAsState(bars.top, Springs.medium(), label = "bars")
  val speedsStart by animateDpAsState(bars.speeds.start, Springs.medium(), label = "speeds start")
  val speedsWidth by animateDpAsState(bars.speeds.width, Springs.medium(), label = "speeds")
  val addStart by animateDpAsState(bars.add.start, Springs.medium(), label = "add")
  val tabsStart by animateDpAsState(bars.tabs?.start ?: 0.dp, Springs.medium(), label = "tabs start")
  val tabsWidth by animateDpAsState(bars.tabs?.width ?: 0.dp, Springs.medium(), label = "tabs")

  // The upright bar has a strip of its own, which the pages end before.
  val isStrip = plan.tabs == Tabs.Strip
  val isStripAtStart = isStrip && !isHandAtEnd
  val lead = if (isStripAtStart) (if (plan.sidebar > 0.dp) 0.dp else startInset) + stripRoom else 0.dp
  val besideStrip = when {
    !isStrip -> Modifier
    isHandAtEnd -> Modifier.windowInsetsPadding(WindowInsets.safeDrawing.only(WindowInsetsSides.End)).padding(end = stripRoom)
    else -> Modifier.windowInsetsPadding(WindowInsets.safeDrawing.only(WindowInsetsSides.Start)).padding(start = stripRoom)
  }
  val pageSides = sides?.copy(first = sides.first - lead)
  val pageWidth = plan.wide - lead - if (isStrip && isHandAtEnd) stripRoom + endInset else 0.dp
  // The page beside the list keeps showing what it had while it goes away, unless it's only somewhere else now.
  var kept by remember { mutableStateOf(beside) }
  if (beside != null) kept = beside
  val part = animateFloatAsState(if (beside != null) 1f else 0f, Springs.medium(), label = "beside")
  val isLeaving by remember { derivedStateOf { part.value > 0.01f } }
  val second = beside ?: kept?.takeIf { isLeaving && sides != null && !sides.isOnFold && it !in pages }

  Box(Modifier.fillMaxSize()) {
    Box(Modifier.fillMaxSize().backdropSource(backdrop, canvas)) {
      Box(besideStrip.fillMaxSize()) {
        CompositionLocalProvider(LocalFloatingSpace provides room) {
          Split(
            pageSides,
            if (second == null) null else {
              {
                val seat = bars.actions.takeIf { isShared }?.let { Seat(true, it.start - startInset - pageMargin, plan.wide - endInset - pageMargin - it.end, it.bottom - end) } ?: Seat(sides?.isUpright == false)
                CompositionLocalProvider(LocalSeat provides seat) { Beside(app, second, open, Modifier.padding(top = top)) }
              }
            }, part = { if (sides?.isOnFold == true) 1f else part.value },
          ) {
            CompositionLocalProvider(LocalSides provides pageSides?.takeIf { it.isOnFold && beside == null }) {
              stack(pages, beside, top) {
                Box(Modifier.fillMaxSize().background(canvas).padding(top = top).clipToBounds()) {
                  tabs(Around(mode, plan.isWide && !hasTabsBelow, hasPanes, beside, pick, openSidebar.takeIf { isStrip && plan.canHaveSidebar && plan.sidebar == 0.dp }))
                  if (second != null && sides?.isUpright == true) SideFade(Modifier.align(Alignment.CenterEnd))
                }
              }
            }
          }
        }
        // What scrolls under the bars fades, so that its words don't mix with theirs. A transfer beside the list has the same above its own buttons.
        val under = if (pageSides?.isUpright == true && (pageSides.isOnFold || second != null)) pageSides.first else pageWidth
        Appearing(hasBars && !isShared, Modifier.align(Alignment.BottomStart)) { Box(Modifier.width(under)) { SoftEdge(reach) } }
      }
      Appearing(isAdding && hasAddButton && hasBars) { Box(Modifier.fillMaxSize().background(Color.Black.copy(alpha = 0.12f)).pointerInput(Unit) { detectTapGestures { isAdding = false } }) }
    }
    val atStart = Modifier.align(Alignment.BottomStart)
    // It grows away from the edge that it's at. Opened it lies over what's beside it.
    val isAddAtEnd = bars.add.start + rowHeight / 2 > plan.wide / 2
    val addPlace = if (isAddAtEnd) Modifier.align(Alignment.BottomEnd).padding(end = (plan.wide - addStart - rowHeight).coerceAtLeast(0.dp)) else atStart.padding(start = addStart.coerceAtLeast(0.dp))
    Kept(hasAddButton && hasBars, addPlace.padding(bottom = bars.add.bottom).zIndex(1f)) {
      val above = if (sides?.isUpright == false) sides.first + sides.hinge else topInset + top
      AddMenu(isAdding, ways(app, pick), backdrop, tall - above - 8.dp - bars.add.bottom, isAddAtEnd) { isAdding = it }
    }
    bars.tabs?.let { place ->
      val isRow = plan.tabs == Tabs.Row
      Kept(hasBars, atStart.padding(start = tabsStart.coerceAtLeast(0.dp), bottom = place.bottom).width(tabsWidth.coerceAtLeast(0.dp))) {
        val size = if (isStrip) Modifier.height(place.height) else Modifier.fillMaxWidth()
        TabBar(app.tab, badges, backdrop, size, plan.isLow && !isRow && !isTiny, !isTiny && !isStrip && (!isRow || fitsNames(place.width)), if (isStrip) place.width else place.height, isStrip) {
          isAdding = false
          // Touching the section that's open goes back to its start.
          if (it != app.tab || app.pages.isNotEmpty()) app.show(it)
        }
      }
    }
    Kept(hasBars, atStart.padding(start = speedsStart.coerceAtLeast(0.dp), bottom = bars.speeds.bottom).width(speedsWidth.coerceAtLeast(0.dp))) {
      Appearing(hasOverview) { SpeedBar(app, last(kind), state, media, moving, composer, backdrop) }
    }
    val across = Modifier.windowInsetsPadding(WindowInsets.safeDrawing.only(WindowInsetsSides.Horizontal))
    if (hasTabsAtTop) Appearing(!isCovered, Modifier.align(Alignment.TopCenter).then(across).padding(top = topInset).padding(horizontal = 16.dp)) {
      TopTabs(app.tab, badges, backdrop, openSidebar = openSidebar) {
        // It stands for all of them, as in the sidebar.
        if (it == Tab.transfers) app.filter = Filter.Kind.All
        if (it != app.tab || app.pages.isNotEmpty()) app.show(it)
      }
    }
    // Where dialogs are, too: on the second side of one that's held like a book.
    val aside = if (sides?.isHalfOpen == true && sides.isUpright) Modifier.padding(start = sides.first + sides.hinge) else Modifier
    if (isMaterial) MaterialNews(app, Modifier.align(Alignment.BottomCenter).then(across).then(aside).padding(bottom = if (isTyping) 0.dp else reach))
    else News(app, Modifier.align(Alignment.TopCenter).then(across).then(aside).padding(top = topInset + 8.dp))
    // Changes to many transfers, with Undo, where the other news are.
    BatchNews(
      app, if (isMaterial) Modifier.align(Alignment.BottomCenter).then(across).then(aside).padding(bottom = if (isTyping) 0.dp else reach)
      else Modifier.align(Alignment.TopCenter).then(across).then(aside).padding(top = topInset + 8.dp))
  }
}

/**
 * Half folded, there are two sides to see, so the first transfer of the list opens by itself. If it's closed, it stays closed until the
 * device is folded again. It goes by itself, too, where there's only room for one.
 */
@Composable
private fun OpensFirst(app: AppModel, mode: ListMode, sides: Sides?, hasTransfers: Boolean) {
  var hasOpened by rememberSaveable { mutableStateOf(false) }
  val isHalfOpen = sides?.isHalfOpen == true
  LaunchedEffect(isHalfOpen, app.tab, hasTransfers) {
    if (!isHalfOpen) hasOpened = false
    else if (app.tab == Tab.transfers && hasTransfers && !hasOpened) {
      hasOpened = true
      val prefs = app.swirl.prefs.values
      if (!app.isSelecting && !mode.isReordering) app.shown(app.transfers.state.value.torrents, prefs.sort, prefs.isSortReversed).firstOrNull()?.let { app.openByItself(TRANSFER + it.id) }
    }
  }
  LaunchedEffect(sides == null) { if (sides == null && app.byItself != null && app.pages.lastOrNull() == app.byItself) app.back() }
}

private const val TRANSFER = "transfer/"

/** How far the lowest bar is from the edge of the screen. It's as close as on an iPhone, where the mark for the home gesture is under it, too. */
@Composable
internal fun barEnd(): Dp {
  val inset = WindowInsets.navigationBars.asPaddingValues().calculateBottomPadding()
  return if (inset <= 32.dp) inset.coerceAtLeast(20.dp) else inset + 8.dp
}

@Composable
private fun Appearing(isThere: Boolean, modifier: Modifier = Modifier, content: @Composable () -> Unit) =
  AnimatedVisibility(isThere, modifier, fadeIn(Springs.medium()), fadeOut(Springs.light())) { content() }

/** The same for glass, which takes a moment to be made: it stays where it is and only isn't shown. */
@Composable
private fun Kept(isThere: Boolean, modifier: Modifier, content: @Composable () -> Unit) {
  val shown = remember { Animatable(if (isThere) 1f else 0f) }
  LaunchedEffect(isThere) { shown.animateTo(if (isThere) 1f else 0f, if (isThere) Springs.medium() else Springs.light()) }
  val isGone by remember { derivedStateOf { shown.value <= 0.01f } }
  Box(modifier.layout { measurable, constraints ->
    val placeable = measurable.measure(constraints)
    // What isn't placed can't be touched or read out either.
    layout(placeable.width, placeable.height) { if (!isGone) placeable.placeWithLayer(0, 0) { alpha = shown.value.coerceIn(0f, 1f) } }
  }) { content() }
}

/**
 * What scrolls under the bars fades above them and is gone from their upper edge on, so that no words shine through the glass or between it.
 * @param bars How far up from the edge of the screen they reach.
 */
@Composable
internal fun SoftEdge(bars: Dp, modifier: Modifier = Modifier) {
  val color = canvas
  val fade = 24.dp
  Box(modifier.fillMaxWidth().height(bars + fade).background(Brush.verticalGradient(0f to color.copy(alpha = 0f), fade / 2 / (bars + fade) to color.copy(alpha = 0.6f), fade / (bars + fade) to color, 1f to color)))
}

/** What scrolls sideways fades at the end of its column, rather than being cut in the middle of the display. It's as wide as the margin, so nothing else is under it. */
@Composable
private fun SideFade(modifier: Modifier) {
  val color = canvas
  val ends = listOf(color.copy(alpha = 0f), color)
  Box(modifier.width(pageMargin).fillMaxHeight().background(Brush.horizontalGradient(if (LocalLayoutDirection.current == LayoutDirection.Rtl) ends.reversed() else ends)))
}

/** The page of the current section. Where each one was scrolled to is remembered. */
@Composable
private fun TabPages(app: AppModel, around: Around) {
  val holder = rememberSaveableStateHolder()
  val reduceMotion = LocalReduceMotion.current
  AnimatedContent(
    app.tab,
    transitionSpec = {
      val side = if (targetState.ordinal > initialState.ordinal) 1 else -1
      if (reduceMotion) fadeIn() togetherWith fadeOut()
      else (slideInHorizontally(Springs.medium()) { it / 7 * side } + fadeIn(Springs.medium())) togetherWith (slideOutHorizontally(Springs.medium()) { -it / 7 * side } + fadeOut(Springs.light()))
    },
    label = "section",
  ) { tab ->
    holder.SaveableStateProvider(tab.name) {
      Box(Modifier.fillMaxSize().background(canvas)) {
        when (tab) {
          Tab.transfers -> if (isMaterial) TransfersPage(app, around.hasPanes, around.openSidebar, around.pick) else AppleTransfers(app, around.mode, around.isWide, around.hasPanes, around.openSidebar, around.pick)
          Tab.media -> MediaPage(app)
          Tab.cloud -> CloudPage(app)
          Tab.feeds -> FeedsPage(app)
          Tab.settings -> SettingsPage(app, around.beside)
        }
      }
    }
  }
}

/** What's open beside the section. */
@Composable
private fun Beside(app: AppModel, page: String, open: OpenPages, modifier: Modifier) {
  BackHandler(app.pages.lastOrNull() == page, app::back)
  AnimatedContent(page, modifier.fillMaxSize().clipToBounds(), { fadeIn(Springs.medium()) togetherWith fadeOut(Springs.light()) }, label = "beside") { name -> Box(Modifier.fillMaxSize().background(canvas)) { open[name](true) } }
}

/** Android's own way to say something, above the bars. */
@Composable
private fun MaterialNews(app: AppModel, modifier: Modifier) {
  val snackbar = remember { SnackbarHostState() }
  LaunchedEffect(app) { app.news.collect { snackbar.showSnackbar(it) } }
  SnackbarHost(snackbar, modifier) { Words(it) }
}

@Composable
private fun Words(news: SnackbarData) = Pushable(isFromTop = false, news::dismiss) { Snackbar(news, shape = MaterialTheme.shapes.large) }

/** A few words that come down from the top and leave again by themselves. */
@Composable
private fun News(app: AppModel, modifier: Modifier) {
  var words by remember { mutableStateOf("") }
  var number by remember { mutableIntStateOf(0) }
  var isThere by remember { mutableStateOf(false) }
  var isHeld by remember { mutableStateOf(false) }
  LaunchedEffect(app) {
    app.news.collect {
      words = it
      number += 1
      isHeld = false
      isThere = true
    }
  }
  LaunchedEffect(number, isHeld) {
    if (!isThere || isHeld) return@LaunchedEffect
    // Longer words take longer to read.
    delay(2_000L + words.length * 30)
    isThere = false
  }
  val isStill = LocalReduceMotion.current
  AnimatedVisibility(
    isThere, modifier, enter = if (isStill) fadeIn() else slideInVertically(Springs.medium()) { -it } + fadeIn(), exit = if (isStill) fadeOut() else slideOutVertically(Springs.medium()) { -it } + fadeOut()) {
    // The shadow needs room inside of what's animated.
    Box(Modifier.padding(horizontal = 24.dp).padding(bottom = 40.dp)) {
      key(number) {
        Pushable(isFromTop = true, { isThere = false }, hold = { isHeld = it }) {
          Text(
            words, Modifier.floats(RoundedCornerShape(24.dp), card, isHigh = true).padding(horizontal = 20.dp, vertical = 12.dp).semantics { liveRegion = LiveRegionMode.Polite },
            style = MaterialTheme.typography.labelLarge, textAlign = TextAlign.Center)
        }
      }
    }
  }
}

/** What can be added, in the order the iPhone has it. */
@Composable
private fun ways(app: AppModel, pick: () -> Unit) = listOf(
  PlusChoice(R.drawable.ic_note_add, stringResource(R.string.open_torrent), pick),
  PlusChoice(R.drawable.ic_add_link, stringResource(R.string.add_magnet_dots)) { app.sheet = SheetContent.Magnet() },
  PlusChoice(R.drawable.ic_paste, stringResource(R.string.paste_link)) { app.paste() },
  PlusChoice(R.drawable.ic_arrow_circle_down, stringResource(R.string.download_from_link)) { app.downloadMedia() },
  PlusChoice(R.drawable.ic_rss, stringResource(R.string.add_feed_dots)) {
    app.show(Tab.feeds)
    app.sheet = SheetContent.Feed()
  },
  PlusChoice(R.drawable.ic_line_share, stringResource(R.string.create_torrent_dots)) { app.sheet = SheetContent.Create },
)

@Composable
private fun choices(app: AppModel, pick: () -> Unit) = listOf(
  PlusChoice(R.drawable.ic_note_add, stringResource(R.string.open_torrent), pick),
  PlusChoice(R.drawable.ic_add_link, stringResource(R.string.add_magnet_dots)) { app.sheet = SheetContent.Magnet() },
  PlusChoice(R.drawable.ic_arrow_circle_down, stringResource(R.string.download_from_link)) { app.downloadMedia() },
  PlusChoice(R.drawable.ic_rss, stringResource(R.string.add_feed_dots)) { app.sheet = SheetContent.Feed() },
  PlusChoice(R.drawable.ic_upload, stringResource(R.string.create_torrent_dots)) { app.sheet = SheetContent.Create },
  PlusChoice(R.drawable.ic_paste, stringResource(R.string.paste_link)) { app.paste() },
)

