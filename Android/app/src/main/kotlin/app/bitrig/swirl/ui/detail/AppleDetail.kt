package app.bitrig.swirl.ui.detail

import androidx.compose.animation.AnimatedContent
import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.togetherWith
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.gestures.awaitEachGesture
import androidx.compose.foundation.gestures.awaitFirstDown
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.WindowInsetsSides
import androidx.compose.foundation.layout.asPaddingValues
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.offset
import androidx.compose.foundation.layout.only
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawing
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.windowInsetsPadding
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.LazyListScope
import androidx.compose.foundation.lazy.LazyListState
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.pager.HorizontalPager
import androidx.compose.foundation.pager.rememberPagerState
import androidx.compose.foundation.selection.selectableGroup
import androidx.compose.foundation.text.TextAutoSize
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.compositionLocalOf
import androidx.compose.runtime.derivedStateOf
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.runtime.snapshotFlow
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.draw.drawBehind
import androidx.compose.ui.geometry.CornerRadius
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.TransformOrigin
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.layout.onSizeChanged
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalLayoutDirection
import androidx.compose.ui.platform.LocalResources
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.onClick
import androidx.compose.ui.semantics.role
import androidx.compose.ui.semantics.selected
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Density
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.IntOffset
import androidx.compose.ui.unit.LayoutDirection
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import app.bitrig.swirl.R
import app.bitrig.swirl.engine.Details
import app.bitrig.swirl.engine.Torrent
import app.bitrig.swirl.feel.LocalHaptics
import app.bitrig.swirl.feel.LocalReduceMotion
import app.bitrig.swirl.feel.Springs
import app.bitrig.swirl.feel.mix
import app.bitrig.swirl.feel.sinks
import app.bitrig.swirl.glass.Backdrop
import app.bitrig.swirl.glass.backdropSource
import app.bitrig.swirl.glass.glass
import app.bitrig.swirl.glass.lightsUpWhenTouched
import app.bitrig.swirl.glass.rememberBackdrop
import app.bitrig.swirl.glass.rememberTouchGlow
import app.bitrig.swirl.system.Format
import app.bitrig.swirl.ui.AppModel
import app.bitrig.swirl.ui.add.MoreIcon
import app.bitrig.swirl.ui.parts.ActionIcon
import app.bitrig.swirl.ui.parts.HeaderButtons
import app.bitrig.swirl.ui.parts.IconButton
import app.bitrig.swirl.ui.parts.LoadingIndicator
import app.bitrig.swirl.ui.parts.LocalMayChange
import app.bitrig.swirl.ui.parts.Ring
import app.bitrig.swirl.ui.parts.canvas
import app.bitrig.swirl.ui.parts.color
import app.bitrig.swirl.ui.parts.hasLargeText
import app.bitrig.swirl.ui.parts.icon
import app.bitrig.swirl.ui.parts.readable
import app.bitrig.swirl.ui.parts.status
import app.bitrig.swirl.ui.shell.ActionRow
import app.bitrig.swirl.ui.shell.LocalSeat
import app.bitrig.swirl.ui.shell.SoftEdge
import app.bitrig.swirl.ui.shell.appleGlass
import app.bitrig.swirl.ui.shell.barEnd
import app.bitrig.swirl.ui.shell.fitsWords
import app.bitrig.swirl.ui.shell.rowHeight
import app.bitrig.swirl.ui.theme.LocalStatusColors
import app.bitrig.swirl.ui.theme.isBroadWindow
import app.bitrig.swirl.ui.theme.isLowWindow
import app.bitrig.swirl.ui.theme.isTinyWindow
import app.bitrig.swirl.ui.transfers.Figure
import app.bitrig.swirl.ui.transfers.Figures
import app.bitrig.swirl.ui.transfers.TransferMenu
import app.bitrig.swirl.ui.transfers.share
import kotlin.math.abs
import kotlin.math.min
import kotlin.math.sin
import kotlinx.coroutines.launch

/** Where the list of a part begins and ends: between what's above it and below it, which it scrolls under. */
internal class PartFrame(val list: LazyListState, val top: Dp, val header: Dp, val bottom: Dp)

internal val LocalPartFrame = compositionLocalOf { PartFrame(LazyListState(), 0.dp, 0.dp, 0.dp) }

/** The bar with the parts, and the room below it. */
private val barHeight = 54.dp
private val barRoom = 62.dp
/** The round buttons at the top. */
private val buttonsHeight = 60.dp

/** The parts' icons as lines, the way the iPhone has them. */
private val Section.sign
  get() = when (this) {
    Section.General -> R.drawable.ic_line_info
    Section.Files -> R.drawable.ic_line_folder
    Section.Peers -> R.drawable.ic_line_people
    Section.Pieces -> R.drawable.ic_line_grid
    Section.Trackers, Section.Activity -> icon
  }

/**
 * Everything about one transfer, as on the iPhone: TransferPage.swift. The numbers scroll away with the part that's shown, and the bar with
 * the parts stays at the top.
 * @param isBeside Whether it's beside the list on a tablet, instead of a page of its own.
 */
@Composable
internal fun AppleDetail(app: AppModel, torrent: Torrent, details: Details?, isBeside: Boolean, back: () -> Unit) {
  val pager = rememberPagerState(app.lastSection) { Section.entries.size }
  val lists = Section.entries.map { section ->
    val key = torrent.id + section.name
    val place = remember(key) { app.partPlaces[key] ?: intArrayOf(0, 0) }
    rememberLazyListState(place[0], place[1]).also { list ->
      LaunchedEffect(list, key) { snapshotFlow { intArrayOf(list.firstVisibleItemIndex, list.firstVisibleItemScrollOffset) }.collect { app.partPlaces[key] = it } }
    }
  }
  val scope = rememberCoroutineScope()
  val haptics = LocalHaptics.current
  val density = LocalDensity.current
  /** Where the bar was touched, while the page is on its way there. */
  var aim by remember { mutableStateOf<Int?>(null) }
  LaunchedEffect(pager.currentPage) {
    if (pager.currentPage != app.lastSection && aim == null) haptics.select()
    app.lastSection = pager.currentPage
  }
  fun go(index: Int) {
    if (index == (aim ?: pager.currentPage)) return
    haptics.select()
    aim = index
    scope.launch {
      try {
        pager.animateScrollToPage(index, animationSpec = Springs.medium())
      } finally {
        if (aim == index) aim = null
      }
    }
  }

  val seat = LocalSeat.current
  val topInset = if (seat.isBelow) 0.dp else WindowInsets.safeDrawing.asPaddingValues().calculateTopPadding()
  val top = topInset + if (isBeside) 0.dp else buttonsHeight
  // On the same line as the row under the list.
  val end = barEnd() + seat.lift
  val tall = rowHeight
  // About right until it's measured.
  var header by remember { mutableFloatStateOf(with(density) { 206.dp.toPx() }) }
  fun goneIn(index: Int) = lists.getOrNull(index)?.run { if (firstVisibleItemIndex == 0) min(firstVisibleItemScrollOffset.toFloat(), header) else header } ?: 0f
  /** How much of the numbers has scrolled away. Between two parts it's between theirs. */
  fun gone(): Float {
    val way = pager.currentPageOffsetFraction
    return mix(goneIn(pager.currentPage), goneIn(pager.currentPage + if (way < 0) -1 else 1), abs(way).coerceIn(0f, 1f))
  }
  val isCollapsed by remember { derivedStateOf { gone() > header * 0.55f } }
  val isStill = LocalReduceMotion.current
  val backdrop = rememberBackdrop()
  val color = canvas
  val rights = transferRights(app)

  Box(
    Modifier.fillMaxSize().background(color).windowInsetsPadding(WindowInsets.safeDrawing.only(if (isBeside && !seat.isBelow) WindowInsetsSides.End else WindowInsetsSides.Horizontal)), Alignment.TopCenter,
  ) {
    Box(Modifier.fillMaxSize().backdropSource(backdrop, color), Alignment.TopCenter) {
      HorizontalPager(pager, Modifier.fillMaxSize(), beyondViewportPageCount = 0) { index ->
        val frame = PartFrame(lists[index], top + barRoom, with(density) { header.toDp() }, end + tall + 24.dp)
        // A server's transfer only takes changes from a device that may control it there.
        CompositionLocalProvider(LocalPartFrame provides frame, LocalMayChange provides rights.controls) { Part(app, torrent, details, Section.entries[index]) }
      }
      // What scrolls past the top fades under the buttons and the clock.
      Box(Modifier.fillMaxWidth().height(top + 12.dp).background(Brush.verticalGradient(0f to color, top / (top + 12.dp) to color.copy(alpha = 0.9f), 1f to color.copy(alpha = 0f))))
      DetailHeader(
        torrent, isBeside,
        Modifier.offset { IntOffset(0, (top.toPx() - gone()).toInt()) }.onSizeChanged { header = it.height.toFloat() }.graphicsLayer {
          val part = gone() / header.coerceAtLeast(1f)
          alpha = (1 - part * 1.4f).coerceIn(0f, 1f)
          transformOrigin = TransformOrigin(0.5f, 0f)
          scaleX = if (isStill) 1f else 1 - 0.06f * part
          scaleY = scaleX
        })
      SoftEdge(end + tall, Modifier.align(Alignment.BottomCenter))
    }
    if (!isBeside) Buttons(app, torrent, isCollapsed, back, Modifier.padding(top = topInset))
    SectionBar(
      { pager.currentPage + pager.currentPageOffsetFraction }, aim ?: pager.currentPage, backdrop, Modifier.offset { IntOffset(0, (top.toPx() + header - gone()).toInt()) }.padding(horizontal = 16.dp).readable(), ::go)
    Actions(app, torrent, backdrop, Modifier.align(Alignment.BottomCenter).padding(start = 16.dp + seat.start, end = 16.dp + seat.end, bottom = end).readable())
  }
}

@Composable
private fun Part(app: AppModel, torrent: Torrent, details: Details?, section: Section) {
  // The general part knows nearly everything from the list, so it never waits.
  if (section == Section.General) return GeneralPart(app, torrent, details ?: Details(torrent))
  if (details == null) return PartList { item { Box(Modifier.padding(top = 60.dp)) { LoadingIndicator() } } }
  when (section) {
    Section.General -> Unit
    Section.Files -> FilesPart(app, torrent, details.files)
    Section.Peers -> PeersPart(app, torrent, details.peers)
    Section.Trackers -> TrackersPart(app, torrent, details.trackers, details.webSeeds, details.webSeedsAreOff)
    Section.Pieces -> PiecesPart(torrent, details.pieces)
    Section.Activity -> ActivityPart(details)
  }
}

/** The list that every part is. */
@Composable
internal fun PartList(spacing: Dp = 0.dp, content: LazyListScope.() -> Unit) {
  val frame = LocalPartFrame.current
  LazyColumn(
    Modifier.fillMaxSize(), frame.list, PaddingValues(start = 16.dp, end = 16.dp, top = frame.top, bottom = frame.bottom), verticalArrangement = Arrangement.spacedBy(spacing),
    horizontalAlignment = Alignment.CenterHorizontally,
  ) {
    // The room of the numbers, which lie over the list.
    item("header") { Spacer(Modifier.height((frame.header - spacing).coerceAtLeast(0.dp))) }
    content()
  }
}

@Composable
private fun Buttons(app: AppModel, torrent: Torrent, hasTitle: Boolean, back: () -> Unit, modifier: Modifier) {
  var hasMenu by remember { mutableStateOf(false) }
  Box(modifier.fillMaxWidth().height(buttonsHeight).padding(horizontal = 14.dp)) {
    HeaderButtons {
      ActionIcon(R.drawable.ic_chevron_left, stringResource(R.string.back), Modifier.align(Alignment.CenterStart), act = back)
      Box(Modifier.align(Alignment.CenterEnd)) {
        IconButton({ hasMenu = true }) { MoreIcon(MaterialTheme.colorScheme.onSurface) }
        TransferMenu(app, setOf(torrent.id), hasMenu, isOnPage = true) { hasMenu = false }
      }
    }
    AnimatedVisibility(hasTitle, Modifier.align(Alignment.Center).padding(horizontal = 60.dp), fadeIn(Springs.medium()), fadeOut(Springs.light())) {
      Text(torrent.name, style = MaterialTheme.typography.titleMedium, maxLines = 1, overflow = TextOverflow.MiddleEllipsis)
    }
  }
}

/** The name, how far it is, and the numbers that change. */
@Composable
private fun DetailHeader(torrent: Torrent, isBeside: Boolean, modifier: Modifier) {
  val status = LocalStatusColors.current
  val quiet = if (torrent.errorMessage != null) status.error else MaterialTheme.colorScheme.onSurfaceVariant
  val density = LocalDensity.current
  // Beside the list it begins on the line of the round buttons there. Outside a flip phone the numbers that change most are enough, so that the parts can be
  // seen without scrolling, and on a phone on its side they're beside the name. The lower half of a foldable has as little room.
  val isBelow = LocalSeat.current.isBelow
  val isTiny = isTinyWindow || (isBelow && !isBroadWindow)
  val isLow = !isTiny && (isBelow || (!isBeside && isLowWindow))
  val name = @Composable { place: Modifier ->
    Row(place, Arrangement.spacedBy(16.dp), Alignment.CenterVertically) {
      val percent = Format.percent(torrent.shownProgress)
      val progress = "${stringResource(R.string.progress)} $percent"
      val isSmall = isTiny || isLow
      Ring(torrent.shownProgress, torrent.activity.color, if (isSmall) 64.dp else 82.dp, Modifier.semantics(mergeDescendants = true) { contentDescription = progress }, isMoving = torrent.downloadRate >= 1) {
        // The ring doesn't grow with the words.
        CompositionLocalProvider(LocalDensity provides Density(density.density, density.fontScale.coerceAtMost(1.1f))) {
          Text(percent, style = (if (isSmall) MaterialTheme.typography.titleMedium else MaterialTheme.typography.titleLarge).copy(fontWeight = FontWeight.Bold, fontFeatureSettings = "tnum"), maxLines = 1)
        }
      }
      Column(Modifier.weight(1f), Arrangement.spacedBy(4.dp)) {
        Text(
          torrent.name, Modifier.semantics { heading() }, style = MaterialTheme.typography.titleLarge.copy(fontWeight = FontWeight.Bold), maxLines = if (isSmall) 2 else if (hasLargeText) 5 else 3, overflow = TextOverflow.Ellipsis)
        Row(horizontalArrangement = Arrangement.spacedBy(4.dp), verticalAlignment = Alignment.CenterVertically) {
          Icon(painterResource(torrent.activity.icon), null, Modifier.size(17.dp), quiet)
          Text(torrent.status(LocalResources.current), color = quiet, style = MaterialTheme.typography.bodyMedium, maxLines = if (isLow) 1 else 3, overflow = TextOverflow.Ellipsis)
        }
      }
    }
  }
  val figures = @Composable { place: Modifier ->
    Figures(listOf(
      Figure(stringResource(R.string.download), Format.rate(torrent.downloadRate), R.drawable.ic_arrow_down, status.download),
      Figure(stringResource(R.string.upload), Format.rate(torrent.uploadRate), R.drawable.ic_arrow_up, status.upload),
      Figure(stringResource(R.string.remaining), if (torrent.isComplete) "—" else Format.eta(torrent.eta)), Figure(stringResource(R.string.size), if (torrent.hasMetadata) Format.bytes(torrent.wantedSize) else "—"),
      Figure(stringResource(R.string.sort_seeds), count(torrent.connectedSeeds, torrent.swarmSeeds)), Figure(stringResource(R.string.sort_peers), count(torrent.connectedPeers, torrent.swarmLeechers))).take(if (isTiny || isLow) 3 else 6), place)
  }
  val sides = modifier.padding(start = 16.dp, end = 16.dp, top = if (isTiny || isLow) 0.dp else if (isBeside) 8.dp else 4.dp, bottom = if (isTiny || isLow) 8.dp else 12.dp).then(if (isBelow) Modifier.fillMaxWidth() else Modifier.readable())
  if (isLow) Row(sides, Arrangement.spacedBy(24.dp), Alignment.CenterVertically) {
    name(Modifier.weight(1f))
    figures(Modifier.weight(1f))
  } else Column(sides, Arrangement.spacedBy(if (isTiny) 8.dp else 16.dp)) {
    name(Modifier)
    figures(Modifier)
  }
}

/** The ones that are connected, and all there are. */
private fun count(connected: Int, all: Int?) = Format.number(connected) + if (all != null) " (${Format.compact(all)})" else ""

/**
 * The parts on a piece of glass with a lens in it. The lens follows a swipe on the page, and a finger can also take it along the bar.
 * @param at Between the first part (0) and the last (5), also halfway through a swipe.
 */
@Composable
private fun SectionBar(at: () -> Float, chosen: Int, backdrop: Backdrop, modifier: Modifier, go: (Int) -> Unit) {
  val glow = rememberTouchGlow()
  val accent = MaterialTheme.colorScheme.primary
  val ink = MaterialTheme.colorScheme.onSurface
  val count = Section.entries.size
  val pick by rememberUpdatedState(go)
  val isMirrored = LocalLayoutDirection.current == LayoutDirection.Rtl
  Row(
    modifier.height(barHeight).lightsUpWhenTouched(glow).appleGlass(backdrop, glow).padding(4.dp)
      .pointerInput(isMirrored) {
        awaitEachGesture {
          val down = awaitFirstDown()
          fun point(x: Float) = pick(((if (isMirrored) size.width - x else x) / size.width * count).toInt().coerceIn(0, count - 1))
          point(down.position.x)
          while (true) {
            val change = awaitPointerEvent().changes.firstOrNull { it.id == down.id }?.takeIf { it.pressed } ?: break
            point(change.position.x)
            change.consume()
          }
        }
      }
      .drawBehind {
        val each = size.width / count
        // It stretches while it's on its way, like a drop.
        val stretch = abs(sin(at() * Math.PI)).toFloat()
        val lens = Size(each * (1 + 0.12f * stretch), size.height * (1 - 0.06f * stretch))
        val left = (if (isMirrored) count - 1 - at() else at()) * each
        drawRoundRect(accent.copy(alpha = 0.2f), Offset(left + (each - lens.width) / 2, (size.height - lens.height) / 2), lens, CornerRadius(lens.height / 2))
      }.selectableGroup(),
  ) {
    // Six of them have to fit, so they don't follow large text sizes.
    val density = LocalDensity.current
    CompositionLocalProvider(LocalDensity provides Density(density.density, density.fontScale.coerceAtMost(1.1f))) {
      Section.entries.forEachIndexed { index, section ->
        val name = stringResource(section.title)
        /** How much of it the lens covers. */
        fun near() = (1 - abs(at() - index)).coerceIn(0f, 1f)
        Column(
          Modifier.weight(1f).height(46.dp).semantics(mergeDescendants = true) {
            contentDescription = name
            role = Role.Tab
            selected = index == chosen
            onClick { pick(index); true }
          }.graphicsLayer {
            alpha = 0.62f + 0.38f * near()
            scaleX = 1 + 0.06f * near()
            scaleY = scaleX
          },
          Arrangement.spacedBy(1.dp, Alignment.CenterVertically), Alignment.CenterHorizontally,
        ) {
          Icon(painterResource(section.sign), null, Modifier.size(21.dp), ink)
          val style = MaterialTheme.typography.labelSmall.copy(fontSize = 10.sp, lineHeight = 13.sp, fontWeight = FontWeight.SemiBold)
          Text(name, Modifier.padding(horizontal = 2.dp), ink, style = style, maxLines = 1, overflow = TextOverflow.Ellipsis, autoSize = TextAutoSize.StepBased(6.sp, style.fontSize, 0.5.sp))
        }
      }
    }
  }
}

/**
 * The things done most, on glass at the bottom where the thumb is.
 * @param isRow Whether it's in the row at the end of a wide window, which has measures of its own.
 * @param isTurned Whether the main one is at the outer edge. A phone has it first.
 */
@Composable
private fun Actions(app: AppModel, torrent: Torrent, backdrop: Backdrop, modifier: Modifier) {
  val haptics = LocalHaptics.current
  val glow = rememberTouchGlow()
  val interaction = remember { MutableInteractionSource() }
  val ids = setOf(torrent.id)
  val isResting = torrent.activity.isResting
  val isInCloud = torrent.destination != null
  // A server's transfer gets only what its rights allow.
  val controls = transferRights(app).controls
  val density = LocalDensity.current
  // The bar has one height, so its words don't follow the largest text sizes.
  CompositionLocalProvider(LocalDensity provides Density(density.density, density.fontScale.coerceAtMost(1.15f))) {
    val style = MaterialTheme.typography.titleMedium
    val words = listOf(stringResource(R.string.pause), stringResource(R.string.resume))
    val main = @Composable { place: Modifier, hasWord: Boolean ->
      Box(
        place.height(rowHeight).alpha(if (controls) 1f else 0.45f).sinks(interaction, 0.96f).lightsUpWhenTouched(glow).glass(backdrop, MaterialTheme.colorScheme.primary.copy(alpha = 0.94f), glow = glow)
          .clickable(interaction, null, controls, role = Role.Button) {
            haptics.switched(isResting)
            app.transfers.togglePause(ids)
          }.padding(horizontal = 12.dp), Alignment.Center,
      ) {
        AnimatedContent(isResting, transitionSpec = { fadeIn(Springs.light()) togetherWith fadeOut(Springs.light()) }, contentAlignment = Alignment.Center, label = "pause") { resumes ->
          val word = words[if (resumes) 1 else 0]
          Row(horizontalArrangement = Arrangement.spacedBy(8.dp), verticalAlignment = Alignment.CenterVertically) {
            Icon(painterResource(if (resumes) R.drawable.ic_play else R.drawable.ic_pause), word.takeIf { !hasWord }, Modifier.size(24.dp), Color.White)
            if (hasWord) Text(
              word, Modifier.weight(1f, fill = false), Color.White, style = style, maxLines = 1, overflow = TextOverflow.Ellipsis, autoSize = TextAutoSize.StepBased(10.sp, style.fontSize, 0.5.sp))
          }
        }
      }
    }
    val rounds = listOfNotNull<@Composable () -> Unit>(
      { RoundAction(if (isInCloud) R.drawable.ic_cloud else R.drawable.ic_line_folder, stringResource(if (isInCloud) R.string.show_in_cloud else R.string.show_in_files), backdrop) { app.reveal(torrent.id) } },
      if (!controls) null
      else if (isInCloud) { { RoundAction(R.drawable.ic_cloud, stringResource(R.string.check_cloud_files), backdrop) { app.transfers.recheck(ids) } } }
      else { { RoundAction(R.drawable.ic_line_check_circle, stringResource(R.string.verify_data), backdrop) { app.transfers.recheck(ids) } } },
      { RoundAction(R.drawable.ic_line_share, stringResource(R.string.share), backdrop) { share(app, ids) } },
      if (!controls) null else { { RoundAction(R.drawable.ic_line_trash, stringResource(R.string.remove), backdrop, MaterialTheme.colorScheme.error) { app.requestRemoval(ids) } } })
    // Checking again is in the menu, too, and so is showing the files.
    ActionRow(rounds, if (controls) 1 else 0, modifier) { place, wide -> main(place, wide > rowHeight && fitsWords(words, style, 12.sp, wide - 56.dp)) }
  }
}

@Composable
private fun RoundAction(icon: Int, label: String, backdrop: Backdrop, color: Color = MaterialTheme.colorScheme.onSurface, act: () -> Unit) {
  val glow = rememberTouchGlow()
  val interaction = remember { MutableInteractionSource() }
  Box(
    Modifier.size(rowHeight).sinks(interaction, 0.9f).lightsUpWhenTouched(glow).appleGlass(backdrop, glow).clickable(interaction, null, role = Role.Button, onClick = act).semantics { contentDescription = label },
    Alignment.Center,
  ) { Icon(painterResource(icon), null, Modifier.size(25.dp), color) }
}
