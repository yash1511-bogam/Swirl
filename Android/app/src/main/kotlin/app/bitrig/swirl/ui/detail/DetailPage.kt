package app.bitrig.swirl.ui.detail

import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.WindowInsetsSides
import androidx.compose.foundation.layout.asPaddingValues
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.navigationBars
import androidx.compose.foundation.layout.only
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawing
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.statusBars
import androidx.compose.foundation.layout.windowInsetsPadding
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.LazyListScope
import androidx.compose.foundation.pager.HorizontalPager
import androidx.compose.foundation.pager.rememberPagerState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.text.TextAutoSize
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.PrimaryScrollableTabRow
import androidx.compose.material3.PrimaryTabRow
import androidx.compose.material3.Tab
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalResources
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Density
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.lifecycle.repeatOnLifecycle
import app.bitrig.swirl.R
import app.bitrig.swirl.engine.Details
import app.bitrig.swirl.engine.Torrent
import app.bitrig.swirl.feel.LocalHaptics
import app.bitrig.swirl.feel.sinks
import app.bitrig.swirl.glass.Backdrop
import app.bitrig.swirl.glass.backdropSource
import app.bitrig.swirl.glass.glass
import app.bitrig.swirl.glass.lightsUpWhenTouched
import app.bitrig.swirl.glass.rememberBackdrop
import app.bitrig.swirl.glass.rememberTouchGlow
import app.bitrig.swirl.system.Format
import app.bitrig.swirl.ui.AppModel
import app.bitrig.swirl.ui.SheetContent
import app.bitrig.swirl.ui.parts.ActionIcon
import app.bitrig.swirl.ui.parts.IconButton
import app.bitrig.swirl.ui.parts.LoadingIndicator
import app.bitrig.swirl.ui.parts.Ring
import app.bitrig.swirl.ui.parts.Skeleton
import app.bitrig.swirl.ui.parts.canvas
import app.bitrig.swirl.ui.parts.color
import app.bitrig.swirl.ui.parts.hasLargeText
import app.bitrig.swirl.ui.parts.readable
import app.bitrig.swirl.ui.parts.status
import app.bitrig.swirl.ui.shell.ActionRow
import app.bitrig.swirl.ui.shell.SoftEdge
import app.bitrig.swirl.ui.shell.barEnd
import app.bitrig.swirl.ui.shell.fitsWords
import app.bitrig.swirl.ui.shell.glassTint
import app.bitrig.swirl.ui.shell.rowHeight
import app.bitrig.swirl.ui.theme.LocalStatusColors
import app.bitrig.swirl.ui.theme.isBroadWindow
import app.bitrig.swirl.ui.theme.isLowWindow
import app.bitrig.swirl.ui.theme.isMaterial
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch

/** The six sections of a transfer, with the Mac app's icons. */
enum class Section(val title: Int, val icon: Int) {
  General(R.string.general, R.drawable.ic_info), Files(R.string.files, R.drawable.ic_folder), Peers(R.string.peers, R.drawable.ic_group),
  Trackers(R.string.trackers, R.drawable.ic_tracker), Pieces(R.string.pieces, R.drawable.ic_pieces), Activity(R.string.activity, R.drawable.ic_chart)
}

/** @param isBeside Whether it's beside the list on a tablet, instead of a page of its own. */
@Composable
fun DetailPage(app: AppModel, id: String, back: () -> Unit, isBeside: Boolean = false) {
  val state by app.transfers.state.collectAsStateWithLifecycle()
  var last by remember { mutableStateOf(app.transfers.find(id)) }
  state.torrents.firstOrNull { it.id == id }?.let { last = it }
  // Removed while it was open, or not there yet after the app was closed by Android.
  val torrent = last ?: return Box(Modifier.fillMaxSize().background(canvas), Alignment.Center) { LoadingIndicator() }
  var details by remember { mutableStateOf<Details?>(null) }
  val owner = LocalLifecycleOwner.current
  LaunchedEffect(id) {
    owner.repeatOnLifecycle(Lifecycle.State.STARTED) {
      while (true) {
        runCatching { app.transfers.details(id) }.onSuccess { details = it }
        delay(1_000)
      }
    }
  }

  if (!isMaterial) return AppleDetail(app, torrent, details, isBeside, back)

  val pager = rememberPagerState(app.lastSection) { Section.entries.size }
  val scope = rememberCoroutineScope()
  val haptics = LocalHaptics.current
  LaunchedEffect(pager.currentPage) {
    if (pager.currentPage != app.lastSection) haptics.select()
    app.lastSection = pager.currentPage
  }
  val backdrop = rememberBackdrop()
  val isRow = isBeside || isBroadWindow

  Box(Modifier.fillMaxSize().background(canvas)) {
    Box(Modifier.fillMaxSize().backdropSource(backdrop, canvas)) {
      Column(Modifier.fillMaxSize().windowInsetsPadding(WindowInsets.safeDrawing.only(WindowInsetsSides.Horizontal))) {
        Header(torrent, back)
        SectionTabs(pager.currentPage) { scope.launch { pager.animateScrollToPage(it) } }
        HorizontalPager(pager, Modifier.weight(1f), beyondViewportPageCount = 0) { index ->
          val section = Section.entries[index]
          // The general section knows nearly everything from the list, so it never waits.
          val shown = details ?: if (section == Section.General) Details(torrent) else null
          if (shown == null) SectionList { item { Skeleton(Modifier.readable()) } }
          else when (section) {
            Section.General -> GeneralSection(app, torrent, shown)
            Section.Files -> FilesSection(app, torrent, shown.files)
            Section.Peers -> PeersSection(app, torrent, shown.peers)
            Section.Trackers -> TrackersSection(app, torrent, shown.trackers)
            Section.Pieces -> PiecesSection(torrent, shown.pieces)
            Section.Activity -> ActivitySection(shown)
          }
        }
      }
      // The same as under the list beside it.
      val bars = if (isRow) barEnd() + rowHeight else WindowInsets.navigationBars.asPaddingValues().calculateBottomPadding() + 76.dp
      SoftEdge(bars, Modifier.align(Alignment.BottomCenter))
    }
    if (isRow) DetailRow(app, torrent, backdrop, !isLowWindow, Modifier.align(Alignment.BottomCenter).windowInsetsPadding(WindowInsets.safeDrawing.only(WindowInsetsSides.Horizontal)).padding(start = 16.dp, end = 16.dp, bottom = barEnd()).readable())
    else DetailActions(app, torrent, backdrop, Modifier.align(Alignment.BottomCenter).windowInsetsPadding(WindowInsets.safeDrawing.only(WindowInsetsSides.Bottom + WindowInsetsSides.Horizontal)).padding(bottom = 12.dp))
  }
}

/** All six fit beside each other, and only scroll when the text is large. */
@Composable
private fun SectionTabs(chosen: Int, choose: (Int) -> Unit) {
  val tabs = @Composable {
    Section.entries.forEachIndexed { index, section ->
      val isChosen = index == chosen
      Tab(isChosen, { choose(index) }, Modifier.height(60.dp), unselectedContentColor = MaterialTheme.colorScheme.onSurfaceVariant) {
        Icon(painterResource(section.icon), null, Modifier.size(22.dp))
        Text(
          stringResource(section.title), Modifier.padding(horizontal = 4.dp, vertical = 4.dp), style = MaterialTheme.typography.labelMedium, maxLines = 1,
          autoSize = TextAutoSize.StepBased(9.sp, MaterialTheme.typography.labelMedium.fontSize, 0.5.sp))
      }
    }
  }
  if (hasLargeText) PrimaryScrollableTabRow(chosen, containerColor = Color.Transparent, edgePadding = 12.dp, divider = {}, minTabWidth = 88.dp, tabs = tabs)
  else PrimaryTabRow(chosen, Modifier.padding(horizontal = 8.dp), containerColor = Color.Transparent, divider = {}, tabs = tabs)
}

/** The list every section is, with room at its end for the actions that float over it. */
@Composable
fun SectionList(content: LazyListScope.() -> Unit) {
  val bottom = if (isBroadWindow) barEnd() + rowHeight + 24.dp else WindowInsets.navigationBars.asPaddingValues().calculateBottomPadding() + 96.dp
  LazyColumn(
    Modifier.fillMaxSize(), contentPadding = PaddingValues(start = 16.dp, end = 16.dp, top = 12.dp, bottom = bottom),
    verticalArrangement = Arrangement.spacedBy(16.dp), horizontalAlignment = Alignment.CenterHorizontally, content = content)
}

@Composable
private fun Header(torrent: Torrent, back: () -> Unit) {
  val status = LocalStatusColors.current
  Column(Modifier.windowInsetsPadding(WindowInsets.statusBars).padding(bottom = 4.dp)) {
    Row(Modifier.fillMaxWidth().padding(start = 4.dp, end = 20.dp, top = 4.dp), Arrangement.spacedBy(8.dp), Alignment.CenterVertically) {
      IconButton(back) { Icon(painterResource(R.drawable.ic_back), stringResource(R.string.back)) }
      Ring(torrent.shownProgress, torrent.activity.color, 68.dp, isMoving = torrent.downloadRate >= 1) {
        Text(Format.percent(torrent.shownProgress), style = MaterialTheme.typography.labelLarge.copy(fontFeatureSettings = "tnum"))
      }
      Column(Modifier.weight(1f).padding(start = 8.dp)) {
        Text(torrent.name, Modifier.semantics { heading() }, style = MaterialTheme.typography.titleLargeEmphasized, maxLines = 3, overflow = TextOverflow.Ellipsis)
        Text(torrent.status(LocalResources.current), color = if (torrent.errorMessage != null) status.error else MaterialTheme.colorScheme.onSurfaceVariant, style = MaterialTheme.typography.bodyMedium)
      }
    }
    FlowRow(Modifier.fillMaxWidth().padding(horizontal = 20.dp, vertical = 8.dp), Arrangement.spacedBy(12.dp), Arrangement.spacedBy(4.dp), maxItemsInEachRow = if (hasLargeText) 2 else 4) {
      Stat(stringResource(R.string.download), Format.rate(torrent.downloadRate), Modifier.weight(1f), R.drawable.ic_arrow_down, status.download)
      Stat(stringResource(R.string.upload), Format.rate(torrent.uploadRate), Modifier.weight(1f), R.drawable.ic_arrow_up, status.upload)
      Stat(stringResource(R.string.ratio), Format.ratio(torrent.ratio), Modifier.weight(0.7f))
      Stat(stringResource(R.string.peers), "${torrent.connectedSeeds} · ${torrent.connectedPeers}", Modifier.weight(0.8f))
    }
  }
}

@Composable
private fun Stat(title: String, value: String, modifier: Modifier, icon: Int? = null, color: Color = Color.Unspecified) {
  Column(modifier.semantics(mergeDescendants = true) {}) {
    Text(title, color = MaterialTheme.colorScheme.onSurfaceVariant, style = MaterialTheme.typography.labelMedium, maxLines = 1, overflow = TextOverflow.Ellipsis)
    Row(verticalAlignment = Alignment.CenterVertically) {
      if (icon != null) Icon(painterResource(icon), null, Modifier.size(15.dp), color)
      Text(value, style = MaterialTheme.typography.titleSmall.copy(fontFeatureSettings = "tnum"), maxLines = 1, overflow = TextOverflow.Ellipsis)
    }
  }
}

/** The most important actions, on glass. */
@Composable
private fun DetailActions(app: AppModel, torrent: Torrent, backdrop: Backdrop, modifier: Modifier) {
  val haptics = LocalHaptics.current
  val glow = rememberTouchGlow()
  val interaction = remember { MutableInteractionSource() }
  val ids = setOf(torrent.id)
  val isResting = torrent.activity.isResting
  val label = stringResource(if (isResting) R.string.resume else R.string.pause)
  Row(modifier.height(64.dp).lightsUpWhenTouched(glow).glass(backdrop, glassTint(), glow = glow).padding(8.dp), Arrangement.spacedBy(2.dp), Alignment.CenterVertically) {
    Row(
      Modifier.fillMaxHeight().sinks(interaction, 0.94f).clip(CircleShape).background(MaterialTheme.colorScheme.primary)
        .clickable(interaction, null, role = Role.Button) {
          haptics.switched(isResting)
          app.transfers.togglePause(ids)
        }
        .padding(horizontal = 24.dp).semantics { contentDescription = label },
      Arrangement.spacedBy(8.dp), Alignment.CenterVertically,
    ) {
      Icon(painterResource(if (isResting) R.drawable.ic_play else R.drawable.ic_pause), null, Modifier.size(24.dp), MaterialTheme.colorScheme.onPrimary)
      Text(label, color = MaterialTheme.colorScheme.onPrimary, style = MaterialTheme.typography.labelLarge)
    }
    if (torrent.destination == null) ActionIcon(R.drawable.ic_folder, stringResource(R.string.show_in_files)) { app.reveal(torrent.id) }
    else ActionIcon(R.drawable.ic_cloud, stringResource(R.string.show_in_cloud)) { app.reveal(torrent.id) }
    if (torrent.destination == null) ActionIcon(R.drawable.ic_verify, stringResource(R.string.verify_data)) { app.transfers.recheck(ids) }
    ActionIcon(R.drawable.ic_delete, stringResource(R.string.remove), color = MaterialTheme.colorScheme.error) { app.requestRemoval(ids) }
    ActionIcon(R.drawable.ic_more, stringResource(R.string.more)) { app.sheet = SheetContent.Actions(ids) }
  }
}

/** The same in the row at the end of a wide window, each on a piece of glass of its own. */
@Composable
private fun DetailRow(app: AppModel, torrent: Torrent, backdrop: Backdrop, isTurned: Boolean, modifier: Modifier) {
  val haptics = LocalHaptics.current
  val interaction = remember { MutableInteractionSource() }
  val ids = setOf(torrent.id)
  val isResting = torrent.activity.isResting
  val isInCloud = torrent.destination != null
  val density = LocalDensity.current
  // The row has one height, so its words don't follow the largest text sizes.
  CompositionLocalProvider(LocalDensity provides Density(density.density, density.fontScale.coerceAtMost(1.15f))) {
    val style = MaterialTheme.typography.labelLarge
    val words = listOf(stringResource(R.string.pause), stringResource(R.string.resume))
    val rounds = listOfNotNull<@Composable () -> Unit>(
      { RowAction(if (isInCloud) R.drawable.ic_cloud else R.drawable.ic_folder, stringResource(if (isInCloud) R.string.show_in_cloud else R.string.show_in_files), backdrop) { app.reveal(torrent.id) } },
      if (isInCloud) null else { { RowAction(R.drawable.ic_verify, stringResource(R.string.verify_data), backdrop) { app.transfers.recheck(ids) } } },
      { RowAction(R.drawable.ic_more, stringResource(R.string.more), backdrop) { app.sheet = SheetContent.Actions(ids) } },
      { RowAction(R.drawable.ic_delete, stringResource(R.string.remove), backdrop, MaterialTheme.colorScheme.error) { app.requestRemoval(ids) } })
    ActionRow(rounds, isTurned, modifier) { place, wide ->
      val word = words[if (isResting) 1 else 0]
      val hasWord = wide > rowHeight && fitsWords(words, style, 12.sp, wide - 56.dp)
      Row(
        place.sinks(interaction, 0.94f).clip(CircleShape).background(MaterialTheme.colorScheme.primary).clickable(interaction, null, role = Role.Button) {
          haptics.switched(isResting)
          app.transfers.togglePause(ids)
        }.padding(horizontal = 12.dp).semantics { contentDescription = word },
        Arrangement.spacedBy(8.dp, Alignment.CenterHorizontally), Alignment.CenterVertically,
      ) {
        Icon(painterResource(if (isResting) R.drawable.ic_play else R.drawable.ic_pause), null, Modifier.size(24.dp), MaterialTheme.colorScheme.onPrimary)
        if (hasWord) Text(word, Modifier.weight(1f, fill = false), MaterialTheme.colorScheme.onPrimary, style = style, maxLines = 1, autoSize = TextAutoSize.StepBased(10.sp, style.fontSize, 0.5.sp))
      }
    }
  }
}

@Composable
private fun RowAction(icon: Int, label: String, backdrop: Backdrop, color: Color = MaterialTheme.colorScheme.onSurfaceVariant, act: () -> Unit) {
  val glow = rememberTouchGlow()
  val interaction = remember { MutableInteractionSource() }
  Box(
    Modifier.size(rowHeight).sinks(interaction, 0.9f).lightsUpWhenTouched(glow).glass(backdrop, glassTint(), glow = glow).clickable(interaction, null, role = Role.Button, onClick = act).semantics { contentDescription = label },
    Alignment.Center,
  ) { Icon(painterResource(icon), null, Modifier.size(24.dp), color) }
}
