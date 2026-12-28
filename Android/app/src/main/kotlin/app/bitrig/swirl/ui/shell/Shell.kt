package app.bitrig.swirl.ui.shell

import androidx.activity.compose.BackHandler
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.animation.AnimatedContent
import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.core.Animatable
import androidx.compose.animation.core.animateDpAsState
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
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.RowScope
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.WindowInsetsSides
import androidx.compose.foundation.layout.asPaddingValues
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
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.layout.windowInsetsPadding
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Snackbar
import androidx.compose.material3.SnackbarHost
import androidx.compose.material3.SnackbarHostState
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.derivedStateOf
import androidx.compose.runtime.getValue
import androidx.compose.runtime.movableContentOf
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
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.lifecycle.viewmodel.compose.viewModel
import app.bitrig.swirl.R
import app.bitrig.swirl.feel.LocalReduceMotion
import app.bitrig.swirl.feel.PageStack
import app.bitrig.swirl.feel.Springs
import app.bitrig.swirl.glass.backdropSource
import app.bitrig.swirl.glass.rememberBackdrop
import app.bitrig.swirl.store.Tab
import app.bitrig.swirl.ui.AppModel
import app.bitrig.swirl.ui.Filter
import app.bitrig.swirl.ui.PageContent
import app.bitrig.swirl.ui.SheetContent
import app.bitrig.swirl.ui.cloud.CloudPage
import app.bitrig.swirl.ui.detail.DetailPage
import app.bitrig.swirl.ui.feeds.FeedsPage
import app.bitrig.swirl.ui.media.ComposerModel
import app.bitrig.swirl.ui.media.MediaPage
import app.bitrig.swirl.ui.parts.Empty
import app.bitrig.swirl.ui.parts.LocalFloatingSpace
import app.bitrig.swirl.ui.parts.canvas
import app.bitrig.swirl.ui.parts.card
import app.bitrig.swirl.ui.parts.floats
import app.bitrig.swirl.ui.settings.SettingsPage
import app.bitrig.swirl.ui.theme.LocalFolds
import app.bitrig.swirl.ui.theme.between
import app.bitrig.swirl.ui.theme.isMaterial
import app.bitrig.swirl.ui.theme.isTinyWindow
import app.bitrig.swirl.ui.theme.table
import app.bitrig.swirl.ui.transfers.AppleTransfers
import app.bitrig.swirl.ui.transfers.ListMode
import app.bitrig.swirl.ui.transfers.Moving
import app.bitrig.swirl.ui.transfers.TransfersPage
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.collectLatest

/** How the window is laid out: a tab bar on phones, a rail in landscape and on small tablets, and a sidebar beside two panes on large ones. */
enum class Layout { Phone, Rail, Sidebar }

@Composable
fun Shell(app: AppModel) {
  val pickTorrent = rememberLauncherForActivityResult(ActivityResultContracts.OpenMultipleDocuments()) { files -> files.forEach(app::open) }
  val pick = {
    // Many providers don't know the type of torrent files, so anything can be picked.
    pickTorrent.launch(arrayOf("application/x-bittorrent", "application/octet-stream", "*/*"))
  }
  // Open pages keep everything they have when the look is changed, which is done on one of them.
  val sections = remember(app) { movableContentOf { layout: Layout, pick: () -> Unit -> Sections(app, layout, pick) } }
  val stack = remember(app) {
    movableContentOf { pages: List<String>, room: Dp, top: Dp, below: @Composable () -> Unit ->
      PageStack(pages, app::back, below = below) { page -> OpenPage(app, page, if (page.startsWith(TRANSFER)) 0.dp else room, if (page.startsWith(TRANSFER)) 0.dp else top) }
    }
  }
  val folds = LocalFolds.current
  BoxWithConstraints(Modifier.fillMaxSize().background(canvas)) {
    if (!isMaterial) return@BoxWithConstraints AppleShell(app, stack, maxWidth, maxHeight, pick)
    val layout = when {
      maxHeight < 500.dp && maxWidth < 840.dp -> Layout.Phone
      // Standing like a laptop, everything that's touched is within reach at the end.
      maxWidth < 600.dp || (maxWidth < 1040.dp && folds.table != null) -> Layout.Phone
      maxWidth >= 1040.dp -> Layout.Sidebar
      else -> Layout.Rail
    }
    val width = maxWidth
    if (layout == Layout.Phone) {
      stack(app.pages.toList(), 0.dp, 0.dp) { sections(layout, pick) }
    } else {
      Row(Modifier.fillMaxSize()) {
        if (layout == Layout.Rail) Rail(app, choices(app, pick)) else Sidebar(app, choices(app, pick))
        val bar = if (layout == Layout.Rail) 96.dp else 276.dp
        val fold = folds.between(bar)
        val hasTwoPanes = app.tab == Tab.transfers && (fold != null || width - bar >= 740.dp)
        val beside = if (fold != null) width - fold.start else if (layout == Layout.Rail) 390.dp else 440.dp
        val start = WindowInsets.safeDrawing.only(WindowInsetsSides.Start)
        Box(Modifier.weight(1f).fillMaxHeight().consumeWindowInsets(start).clipToBounds()) {
          if (hasTwoPanes) TwoPanes(app, beside, fold?.hinge ?: 0.dp) { sections(layout, pick) }
          else stack(app.pages.toList(), 0.dp, 0.dp) { sections(layout, pick) }
        }
      }
    }
    Dialogs(app)
  }
}

/**
 * @param room What the page leaves at its end for the bars.
 * @param top What it leaves above it for the tabs of a tablet.
 */
@Composable
private fun OpenPage(app: AppModel, page: String, room: Dp, top: Dp) = CompositionLocalProvider(LocalFloatingSpace provides room) {
  Box(Modifier.fillMaxSize().background(canvas).padding(top = top)) { PageContent(app, page, app::back) }
}

private typealias Pages = @Composable (pages: List<String>, room: Dp, top: Dp, below: @Composable () -> Unit) -> Unit

/**
 * The list, and the chosen transfer beside it.
 * @param width How much the transfer gets, with what the hinge takes away from it.
 */
@Composable
private fun TwoPanes(app: AppModel, width: Dp, hinge: Dp, list: @Composable () -> Unit) {
  BackHandler(app.pages.isNotEmpty(), app::back)
  Row(Modifier.fillMaxSize()) {
    Box(Modifier.weight(1f).consumeWindowInsets(WindowInsets.safeDrawing.only(WindowInsetsSides.End))) { list() }
    Box(Modifier.width(width).fillMaxHeight().padding(start = hinge).clipToBounds()) {
      val page = app.pages.lastOrNull()
      AnimatedContent(page, transitionSpec = { fadeIn(Springs.medium()) togetherWith fadeOut(Springs.light()) }, label = "detail") { name ->
        if (name != null) PageContent(app, name, app::back)
        else Box(Modifier.fillMaxSize().background(canvas), Alignment.Center) {
          Empty(stringResource(R.string.no_selection), stringResource(R.string.no_selection_detail), icon = R.drawable.ic_info)
        }
      }
    }
  }
}

/** The current section, with everything that floats over it. */
@Composable
private fun Sections(app: AppModel, layout: Layout, pick: () -> Unit) {
  val backdrop = rememberBackdrop()
  val state by app.transfers.state.collectAsStateWithLifecycle()
  val media by app.swirl.media.items.collectAsStateWithLifecycle()
  val feeds by app.swirl.feeds.state.collectAsStateWithLifecycle()
  val settings by app.settings.state.collectAsStateWithLifecycle()
  val holder = rememberSaveableStateHolder()
  val reduceMotion = LocalReduceMotion.current
  var isAdding by remember { mutableStateOf(false) }
  LaunchedEffect(app.sheet, app.pages.size) { isAdding = false }
  val snackbar = remember { SnackbarHostState() }
  LaunchedEffect(Unit) { app.news.collect { snackbar.showSnackbar(it) } }

  // Nothing floats over the keyboard, so there's room for what's being searched.
  val keyboard = WindowInsets.ime
  val density = LocalDensity.current
  val isTyping by remember(keyboard, density) { derivedStateOf { keyboard.getBottom(density) > 0 } }
  val isTiny = isTinyWindow
  val kind = capsule(app, state, media).takeIf { !isTiny || it == Capsule.Actions } ?: Capsule.None
  val floating = if (isTyping) 0.dp else (if (layout == Layout.Phone) 70.dp else 0.dp) + kind.height
  Box(Modifier.fillMaxSize()) {
    Box(Modifier.fillMaxSize().backdropSource(backdrop, canvas)) {
      CompositionLocalProvider(LocalFloatingSpace provides floating) {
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
                Tab.transfers -> TransfersPage(app, pick)
                Tab.media -> MediaPage(app)
                Tab.cloud -> CloudPage(app)
                Tab.feeds -> FeedsPage(app)
                Tab.settings -> SettingsPage(app)
              }
            }
          }
        }
      }
    }
    PlusMenu(
      isAdding, choices(app, pick), backdrop,
      Modifier.align(Alignment.BottomEnd).windowInsetsPadding(WindowInsets.safeDrawing).padding(end = 12.dp, bottom = 84.dp, top = 20.dp)) { isAdding = false }
    Column(
      Modifier.align(Alignment.BottomCenter).fillMaxWidth().windowInsetsPadding(WindowInsets.safeDrawing.only(WindowInsetsSides.Horizontal + WindowInsetsSides.Bottom)),
      horizontalAlignment = Alignment.CenterHorizontally,
    ) {
      SnackbarHost(snackbar) { Snackbar(it, shape = MaterialTheme.shapes.large) }
      if (!isAdding && !isTyping && (!isTiny || kind == Capsule.Actions)) FloatingCapsule(app, state, media, settings.alternativeSpeedsEnabled, backdrop)
      if (layout == Layout.Phone && !isTyping) {
        Row(Modifier.widthIn(max = 520.dp).padding(start = 12.dp, end = 12.dp, bottom = 8.dp), Arrangement.spacedBy(12.dp), Alignment.CenterVertically) {
          TabBar(app.tab, mapOf(Tab.feeds to feeds.unread, Tab.media to media.count { it.isActive }), backdrop, Modifier.weight(1f)) {
            isAdding = false
            app.tab = it
          }
          PlusButton(isAdding, backdrop) { isAdding = !isAdding }
        }
      }
    }
  }
}

// Swirl's own look

/** How the app is laid out the way it is on an iPhone and iPad. The bars lie over everything but a transfer's page, which has its own. */
@Composable
private fun AppleShell(app: AppModel, stack: Pages, width: Dp, height: Dp, pick: () -> Unit) {
  val folds = LocalFolds.current
  // A phone on its side is as wide as a small tablet, and so is the outside of a wide foldable. They're still phones.
  val isWide = width >= 600.dp && height >= 500.dp
  val isLow = !isWide && (width >= 560.dp || height < 480.dp)
  val hasRoom = isWide && width >= 1040.dp
  // Where there's room for it, the sidebar is there. Elsewhere it comes over the page when it's asked for.
  var hasSidebar by rememberSaveable(hasRoom) { mutableStateOf(hasRoom) }
  // On a device that folds twice, the sidebar, the list and the transfer have a part each.
  val side = folds.firstOrNull { it.isUpright && it.start in 260.dp..400.dp }?.start ?: sidebarWidth
  val taken = if (hasRoom && hasSidebar) side else 0.dp
  val fold = folds.between(taken)
  val panel = if (fold != null) Panel(width - fold.start, fold.hinge, true) else Panel(390.dp, 0.dp, false)
  val hasPanes = isWide && app.tab == Tab.transfers && (fold != null || width - taken >= 740.dp)
  // An open foldable is held at both sides. Its lower corners are within reach of the thumbs, and its top and middle aren't, so the sections
  // are at the end, too: in the first half of it, with what's moving in the other.
  val hasTabsBelow = !isWide || (folds.isNotEmpty() && taken == 0.dp)
  val halves = if (hasTabsBelow && isWide) folds.filter { it.isUpright }.takeIf { it.isNotEmpty() }?.let { Halves(it.first().start, it.last().after) } else null
  val start = WindowInsets.safeDrawing.only(WindowInsetsSides.Start)
  Row(Modifier.fillMaxSize()) {
    AnimatedVisibility(hasRoom && hasSidebar, enter = expandHorizontally(Springs.medium()) + fadeIn(), exit = shrinkHorizontally(Springs.medium()) + fadeOut()) {
      AppleSidebar(app, { hasSidebar = false }, side)
    }
    Box(Modifier.weight(1f).fillMaxHeight().then(if (hasRoom && hasSidebar) Modifier.consumeWindowInsets(start) else Modifier).clipToBounds()) {
      AppleSections(app, stack, height, isWide, isLow, panel.takeIf { hasPanes }, halves, hasTabsBelow, !hasTabsBelow && taken == 0.dp, pick) { hasSidebar = true }
    }
  }
  if (!hasTabsBelow && !hasRoom) SidebarOver(app, hasSidebar, side) { hasSidebar = false }
  Dialogs(app)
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
 * The room for a transfer's page beside the list.
 * @property hinge What's lost of it at its start.
 */
private data class Panel(val width: Dp, val hinge: Dp, val isOnFold: Boolean)

/** How wide the parts of an open foldable are, for the thumb on each side. */
private data class Halves(val start: Dp, val end: Dp)

/**
 * The current section with its open pages, and the bars and buttons that float over them.
 * @param panel What a transfer's page has beside the list, if there's room for that.
 * @param halves The parts that the bars keep to, so that nothing that's touched is on the fold.
 */
@Composable
private fun AppleSections(
  app: AppModel, stack: Pages, tall: Dp, isWide: Boolean, isLow: Boolean, panel: Panel?, halves: Halves?, hasTabsBelow: Boolean, hasTabsAtTop: Boolean, pick: () -> Unit,
  openSidebar: () -> Unit,
) {
  val hasPanes = panel != null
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

  val pages = if (hasPanes) app.pages.filter { !it.startsWith(TRANSFER) } else app.pages.toList()
  val beside = app.pages.lastOrNull()?.takeIf { hasPanes && it.startsWith(TRANSFER) && !app.isSelecting && !mode.isReordering }
  val isCovered = pages.lastOrNull()?.startsWith(TRANSFER) == true
  // On an iPhone it's only where something can be added, and not where the page itself is about that.
  val hasAddButton = pages.isEmpty() && when (app.tab) {
    Tab.transfers -> state.torrents.isNotEmpty() && !app.isSelecting && !mode.isReordering
    Tab.media -> composer.links.isEmpty()
    Tab.feeds -> feeds.feeds.isNotEmpty()
    else -> false
  }
  // On the outside of a flip phone there's one row of bars, so that there's a page to see. The page itself says how it's going.
  val isTiny = isTinyWindow
  val kind = capsule(app, moving).takeIf { !isTiny || it == Capsule.Actions } ?: Capsule.None

  // Nothing floats over the keyboard, so there's room for what's being searched.
  val density = LocalDensity.current
  val keyboard = WindowInsets.ime
  val isTyping by remember(keyboard, density) { derivedStateOf { keyboard.getBottom(density) > 0 } }
  val end = barEnd()
  val inset = WindowInsets.navigationBars.asPaddingValues().calculateBottomPadding()
  val tabs = if (!hasTabsBelow) 0.dp else if (isLow) 48.dp else 62.dp
  val bars = end + if (halves != null) tabs else tabs + (if (tabs > 0.dp && kind != Capsule.None) 8.dp else 0.dp) + if (kind != Capsule.None) overviewHeight else 0.dp
  // Lists leave 16 at their end by themselves.
  val roomOnPages = if (isTyping) 0.dp else bars - inset
  val room = if (isTyping) 0.dp else roomOnPages + if (hasAddButton && !isTiny) addSize + addGap - 8.dp else 0.dp
  val top = if (hasTabsAtTop) topTabsRoom else 0.dp
  val topInset = WindowInsets.safeDrawing.asPaddingValues().calculateTopPadding()
  val hasBars = !isTyping && !isCovered
  // What's above the bars follows them when one comes or goes.
  val reach by animateDpAsState(bars, Springs.medium(), label = "bars")
  val taken by animateDpAsState(if (beside != null && panel != null) panel.width else 0.dp, Springs.medium(), label = "beside")
  // Beside a transfer, the end of the list is at the fold, where no thumb gets to. Its other corner is under one.
  val isAddAtStart = beside != null && panel?.isOnFold == true
  // Beside the sections, with its middle on theirs.
  val addEnd = if (isTiny) end - (addSize - 48.dp) / 2 else reach + addGap
  val besideTabs by animateDpAsState(if (isTiny && hasAddButton) 16.dp + addSize + 8.dp else 20.dp, Springs.medium(), label = "tabs")

  Box(Modifier.fillMaxSize()) {
    Box(Modifier.fillMaxSize().backdropSource(backdrop, canvas)) {
      stack(pages, roomOnPages, top) {
        Row(Modifier.fillMaxSize().background(canvas).padding(top = top)) {
          Box(Modifier.weight(1f).fillMaxHeight().clipToBounds()) { CompositionLocalProvider(LocalFloatingSpace provides room) { TabPages(app, mode, isWide && !hasTabsBelow, hasPanes, pick) } }
          CompositionLocalProvider(LocalFloatingSpace provides roomOnPages) { Beside(app, beside, panel) }
        }
      }
      // What scrolls under the bars fades, so that its words don't mix with theirs.
      Appearing(hasBars, Modifier.align(Alignment.BottomCenter)) { SoftEdge(reach) }
      Appearing(isAdding && hasAddButton && hasBars) { Box(Modifier.fillMaxSize().background(Color.Black.copy(alpha = 0.12f)).pointerInput(Unit) { detectTapGestures { isAdding = false } }) }
    }
    val sides = Modifier.windowInsetsPadding(WindowInsets.safeDrawing.only(WindowInsetsSides.Horizontal))
    Kept(
      hasAddButton && hasBars,
      if (isAddAtStart) Modifier.align(Alignment.BottomStart).then(sides).padding(start = 16.dp, bottom = addEnd)
      else Modifier.align(Alignment.BottomEnd).then(sides).padding(end = 16.dp + taken.coerceAtLeast(0.dp), bottom = addEnd),
    ) {
      AddMenu(isAdding, ways(app, pick), backdrop, tall - topInset - top - 8.dp - if (isTiny) addEnd else bars + addGap, isAtStart = isAddAtStart) { isAdding = it }
    }
    // Remembered, so that it doesn't change while it leaves.
    var last by remember { mutableStateOf(kind) }
    if (kind != Capsule.None) last = kind
    val overview = @Composable { Appearing(kind != Capsule.None) { OverviewBar(app, last, state, media, moving, backdrop) } }
    val sections = @Composable {
      TabBar(app.tab, badges, backdrop, Modifier.fillMaxWidth(), isLow, !isTiny) {
        isAdding = false
        // Touching the section that's open goes back to its start.
        if (it != app.tab || app.pages.isNotEmpty()) app.show(it)
      }
    }
    if (halves != null) {
      // The fold runs between the two.
      Kept(hasBars, Modifier.align(Alignment.BottomStart).padding(bottom = end)) { Box(Modifier.width(halves.start).then(sides).padding(start = 16.dp, end = 24.dp)) { sections() } }
      Kept(hasBars, Modifier.align(Alignment.BottomEnd).padding(bottom = end)) {
        Box(Modifier.width(halves.end).height(tabs).then(sides).padding(start = 24.dp, end = 16.dp), Alignment.Center) { overview() }
      }
    } else Kept(hasBars, Modifier.align(Alignment.BottomCenter).then(sides).padding(bottom = end)) {
      Column(Modifier.widthIn(max = if (hasTabsBelow) 680.dp else Dp.Infinity).padding(start = 20.dp, end = besideTabs.coerceAtLeast(20.dp)), Arrangement.spacedBy(8.dp)) {
        overview()
        if (hasTabsBelow) sections()
      }
    }
    if (isWide) Appearing(hasTabsAtTop && !isCovered, Modifier.align(Alignment.TopCenter).then(sides).padding(top = topInset).padding(horizontal = 16.dp)) {
      TopTabs(app.tab, badges, backdrop, openSidebar = openSidebar) {
        // It stands for all of them, as in the sidebar.
        if (it == Tab.transfers) app.filter = Filter.Kind.All
        if (it != app.tab || app.pages.isNotEmpty()) app.show(it)
      }
    }
    News(app, Modifier.align(Alignment.TopCenter).then(sides).padding(top = topInset + 8.dp))
  }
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

/** @param bars How far up from the edge of the screen the bars reach. */
@Composable
private fun SoftEdge(bars: Dp) {
  val color = canvas
  val fade = 24.dp
  Box(Modifier.fillMaxWidth().height(bars + fade).background(Brush.verticalGradient(0f to color.copy(alpha = 0f), fade / (bars + fade) to color.copy(alpha = 0.78f), 1f to color.copy(alpha = 0.94f))))
}

/** The page of the current section. Where each one was scrolled to is remembered. */
@Composable
private fun TabPages(app: AppModel, mode: ListMode, isWide: Boolean, hasPanes: Boolean, pick: () -> Unit) {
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
          Tab.transfers -> AppleTransfers(app, mode, isWide, hasPanes, pick)
          Tab.media -> MediaPage(app)
          Tab.cloud -> CloudPage(app)
          Tab.feeds -> FeedsPage(app)
          Tab.settings -> SettingsPage(app)
        }
      }
    }
  }
}

/** The chosen transfer beside the list, if there is one. */
@Composable
private fun RowScope.Beside(app: AppModel, page: String?, panel: Panel?) {
  BackHandler(page != null, app::back)
  // It keeps showing what it had while it goes away.
  var last by remember { mutableStateOf(page) }
  if (page != null) last = page
  var room by remember { mutableStateOf(panel ?: Panel(390.dp, 0.dp, false)) }
  if (panel != null) room = panel
  AnimatedVisibility(page != null, enter = expandHorizontally(Springs.medium(), Alignment.Start) + fadeIn(), exit = shrinkHorizontally(Springs.medium(), Alignment.Start) + fadeOut()) {
    AnimatedContent(last, Modifier.width(room.width).fillMaxHeight().padding(start = room.hinge).clipToBounds(), { fadeIn(Springs.medium()) togetherWith fadeOut(Springs.light()) }, label = "beside") { name ->
      if (name != null) DetailPage(app, name.substringAfter('/'), app::back, isBeside = true, isOnFold = room.isOnFold)
    }
  }
}

/** A few words that come down from the top and leave again by themselves. */
@Composable
private fun News(app: AppModel, modifier: Modifier) {
  var words by remember { mutableStateOf("") }
  var isThere by remember { mutableStateOf(false) }
  LaunchedEffect(app) {
    app.news.collectLatest {
      words = it
      isThere = true
      // Longer words take longer to read.
      delay(2_000L + it.length * 30)
      isThere = false
    }
  }
  val isStill = LocalReduceMotion.current
  AnimatedVisibility(
    isThere, modifier, enter = if (isStill) fadeIn() else slideInVertically(Springs.medium()) { -it } + fadeIn(), exit = if (isStill) fadeOut() else slideOutVertically(Springs.medium()) { -it } + fadeOut()) {
    // The shadow needs room inside of what's animated.
    Box(Modifier.padding(horizontal = 24.dp).padding(bottom = 40.dp)) {
      Text(
        words, Modifier.floats(RoundedCornerShape(24.dp), card, isHigh = true).padding(horizontal = 20.dp, vertical = 12.dp).semantics { liveRegion = LiveRegionMode.Polite },
        style = MaterialTheme.typography.labelLarge, textAlign = TextAlign.Center)
    }
  }
}

/** What can be added, in the order the iPhone has it. */
@Composable
private fun ways(app: AppModel, pick: () -> Unit) = listOf(
  PlusChoice(R.drawable.ic_note_add, stringResource(R.string.open_torrent), pick),
  PlusChoice(R.drawable.ic_add_link, stringResource(R.string.add_magnet_dots)) { app.sheet = SheetContent.Magnet() },
  PlusChoice(R.drawable.ic_paste, stringResource(R.string.paste_link)) { app.paste() },
  PlusChoice(R.drawable.ic_video_library, stringResource(R.string.download_media_dots)) { app.downloadMedia() },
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
  PlusChoice(R.drawable.ic_video_library, stringResource(R.string.download_media_dots)) { app.downloadMedia() },
  PlusChoice(R.drawable.ic_rss, stringResource(R.string.add_feed_dots)) { app.sheet = SheetContent.Feed() },
  PlusChoice(R.drawable.ic_upload, stringResource(R.string.create_torrent_dots)) { app.sheet = SheetContent.Create },
  PlusChoice(R.drawable.ic_paste, stringResource(R.string.paste_link)) { app.paste() },
)

