package app.bitrig.swirl.ui.shell

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.os.Environment
import androidx.compose.animation.animateColorAsState
import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.animation.core.snap
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.gestures.detectTapGestures
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.WindowInsetsSides
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.only
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawing
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.windowInsetsPadding
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.selection.selectable
import androidx.compose.foundation.selection.selectableGroup
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Badge
import androidx.compose.material3.BadgedBox
import androidx.compose.material3.FloatingActionButton
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.LinearProgressIndicator
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.NavigationRailItem
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateMapOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.produceState
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.runtime.withFrameNanos
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.drawBehind
import androidx.compose.ui.draw.rotate
import androidx.compose.ui.geometry.CornerRadius
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Rect
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.layout.boundsInParent
import androidx.compose.ui.layout.onGloballyPositioned
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.selected
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Density
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.core.content.ContextCompat
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import app.bitrig.swirl.R
import app.bitrig.swirl.feel.LocalHaptics
import app.bitrig.swirl.feel.Springs
import app.bitrig.swirl.feel.sinks
import app.bitrig.swirl.glass.Backdrop
import app.bitrig.swirl.glass.lightsUpWhenTouched
import app.bitrig.swirl.glass.rememberTouchGlow
import app.bitrig.swirl.store.Swirl
import app.bitrig.swirl.store.Tab
import app.bitrig.swirl.system.Folders
import app.bitrig.swirl.system.Format
import app.bitrig.swirl.ui.AppModel
import app.bitrig.swirl.ui.Filter
import app.bitrig.swirl.ui.categories.categoriesOf
import app.bitrig.swirl.ui.parts.ActionIcon
import app.bitrig.swirl.ui.parts.Bar
import app.bitrig.swirl.ui.parts.DropdownMenu
import app.bitrig.swirl.ui.parts.DropdownMenuItem
import app.bitrig.swirl.ui.parts.HeaderButtons
import app.bitrig.swirl.ui.parts.LayeredArrow
import app.bitrig.swirl.ui.parts.SectionTitle
import app.bitrig.swirl.ui.parts.hasLargeText
import app.bitrig.swirl.ui.parts.icon
import app.bitrig.swirl.ui.parts.logo
import app.bitrig.swirl.ui.parts.paper
import app.bitrig.swirl.ui.parts.shortTitle
import app.bitrig.swirl.ui.parts.title
import app.bitrig.swirl.ui.theme.LocalIsDark
import app.bitrig.swirl.ui.theme.LocalStatusColors
import app.bitrig.swirl.ui.theme.isMaterial
import app.bitrig.swirl.ui.transfers.sign
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.delay
import kotlinx.coroutines.withContext

@Composable
private fun AddButton(choices: List<PlusChoice>) {
  var isOpen by remember { mutableStateOf(false) }
  Box {
    FloatingActionButton({ isOpen = true }) { Icon(painterResource(R.drawable.ic_add), stringResource(R.string.add_transfer)) }
    DropdownMenu(isOpen, { isOpen = false }, shape = MaterialTheme.shapes.large) {
      choices.forEach { choice ->
        DropdownMenuItem({ Text(choice.title) }, { isOpen = false; choice.act() }, leadingIcon = { Icon(painterResource(choice.icon), null) })
      }
    }
  }
}

/** The sections beside the content, for landscape and small tablets. */
@Composable
fun Rail(app: AppModel, choices: List<PlusChoice>) {
  val haptics = LocalHaptics.current
  val feeds by app.swirl.feeds.state.collectAsStateWithLifecycle()
  BoxWithConstraints(Modifier.fillMaxHeight().background(MaterialTheme.colorScheme.surfaceContainer).windowInsetsPadding(WindowInsets.safeDrawing.only(WindowInsetsSides.Vertical + WindowInsetsSides.Start))) {
    // A phone on its side only has room for the chosen one's name.
    val isLow = maxHeight < 520.dp
    Column(
      Modifier.verticalScroll(rememberScrollState()).padding(8.dp).width(80.dp),
      Arrangement.spacedBy(if (isLow) 0.dp else 8.dp), Alignment.CenterHorizontally,
    ) {
      AddButton(choices)
      Spacer(Modifier.size(8.dp))
      Tab.entries.forEach { tab ->
        NavigationRailItem(
          app.tab == tab,
          {
            if (app.tab != tab) haptics.select()
            app.show(tab)
          },
          { BadgedBox({ if (tab == Tab.feeds && feeds.unread > 0) Badge { Text(feeds.unread.toString()) } }) { Icon(painterResource(tab.icon), null) } },
          label = { Text(stringResource(tab.shortTitle), maxLines = 1, overflow = TextOverflow.Ellipsis) }, alwaysShowLabel = !isLow)
      }
    }
  }
}

/**
 * Everything the Mac app's sidebar has, for large screens.
 * @param choices What its button adds, if there's none beside it.
 * @param close Puts it away, on a foldable that has the sections elsewhere.
 */
@Composable
fun Sidebar(app: AppModel, choices: List<PlusChoice>?, width: Dp = 276.dp, close: (() -> Unit)? = null) {
  val state by app.transfers.state.collectAsStateWithLifecycle()
  val feeds by app.swirl.feeds.state.collectAsStateWithLifecycle()
  val cloud by app.swirl.cloud.state.collectAsStateWithLifecycle()
  val media by app.swirl.media.items.collectAsStateWithLifecycle()
  val web by app.swirl.web.state.collectAsStateWithLifecycle()
  val categories = categoriesOf(app)
  Column(
    Modifier.width(width).fillMaxHeight().background(MaterialTheme.colorScheme.surfaceContainerLow).windowInsetsPadding(WindowInsets.safeDrawing.only(WindowInsetsSides.Top + WindowInsetsSides.Start)),
  ) {
    Row(Modifier.padding(horizontal = 20.dp, vertical = 12.dp), Arrangement.spacedBy(12.dp), Alignment.CenterVertically) {
      LayeredArrow(34.dp)
      Text(stringResource(R.string.app_name), Modifier.weight(1f), style = MaterialTheme.typography.titleLargeEmphasized)
      if (choices != null) AddButton(choices)
      if (close != null) IconButton(close) { Icon(painterResource(R.drawable.ic_line_sidebar), stringResource(R.string.hide_sidebar), Modifier.size(24.dp)) }
    }
    LazyColumn(Modifier.weight(1f).padding(horizontal = 12.dp)) {
      item { SectionTitle(stringResource(R.string.transfers)) }
      items(Filter.Kind.entries) { kind ->
        Item(kind.icon, stringResource(kind.title), state.torrents.count(kind::matches), app.tab == Tab.transfers && app.filter == kind) {
          app.filter = kind
          if (app.tab != Tab.transfers) app.show(Tab.transfers)
        }
      }
      item { SectionTitle(stringResource(R.string.sections)) }
      item { Item(R.drawable.ic_download, stringResource(R.string.downloads), media.size + web.downloads.size, app.tab == Tab.media) { app.show(Tab.media) } }
      item { Item(R.drawable.ic_cloud, stringResource(R.string.cloud_storage), 0, app.tab == Tab.cloud && app.pages.isEmpty()) { app.show(Tab.cloud) } }
      items(cloud.accounts.filter { !it.isRetired }) { account -> Item(account.provider.logo, account.name, 0, "cloud/${account.id}/" in app.pages, true) { app.show(Tab.cloud, "cloud/${account.id}/") } }
      item { Item(R.drawable.ic_rss, stringResource(R.string.all_feeds), feeds.unread, app.tab == Tab.feeds) { app.show(Tab.feeds) } }
      item { Item(R.drawable.ic_settings, stringResource(R.string.settings), 0, app.tab == Tab.settings) { app.show(Tab.settings) } }
      if (categories.isNotEmpty()) item { SectionTitle(stringResource(R.string.categories)) }
      items(categories) { category ->
        Item(R.drawable.ic_folder, category.name, state.torrents.count { it.category == category.id }, app.tab == Tab.transfers && app.filter == Filter.Category(category.id)) {
          app.filter = Filter.Category(category.id)
          app.show(Tab.transfers)
        }
      }
      if (state.labels.isNotEmpty()) item { SectionTitle(stringResource(R.string.labels)) }
      items(state.labels) { label ->
        Item(R.drawable.ic_label, label.name, label.count, app.filter == Filter.Label(label.name)) { app.filter = Filter.Label(label.name); app.show(Tab.transfers) }
      }
      if (state.trackers.isNotEmpty()) item { SectionTitle(stringResource(R.string.trackers)) }
      items(state.trackers.take(12)) { tracker ->
        Item(R.drawable.ic_tracker, tracker.host, tracker.count, app.filter == Filter.Tracker(tracker.host)) { app.filter = Filter.Tracker(tracker.host); app.show(Tab.transfers) }
      }
    }
    // It ends where the row beside it does.
    StorageRow(app, Modifier.padding(start = 24.dp, end = 24.dp, top = 12.dp, bottom = barEnd()))
  }
}

@Composable
private fun Item(icon: Int, title: String, count: Int, isChosen: Boolean, hasOwnColors: Boolean = false, open: () -> Unit) {
  val haptics = LocalHaptics.current
  Row(
    Modifier.fillMaxWidth().clip(CircleShape).background(if (isChosen) MaterialTheme.colorScheme.secondaryContainer else MaterialTheme.colorScheme.surfaceContainerLow)
      .clickable(role = Role.Tab) {
        if (!isChosen) haptics.select()
        open()
      }.semantics { selected = isChosen }.heightIn(min = 48.dp).padding(horizontal = 16.dp),
    Arrangement.spacedBy(12.dp), Alignment.CenterVertically,
  ) {
    val color = if (isChosen) MaterialTheme.colorScheme.onSecondaryContainer else MaterialTheme.colorScheme.onSurfaceVariant
    Icon(painterResource(icon), null, Modifier.size(22.dp), if (hasOwnColors) Color.Unspecified else color)
    Text(title, Modifier.weight(1f), color, style = MaterialTheme.typography.labelLarge, maxLines = 1, overflow = TextOverflow.Ellipsis)
    if (count > 0) Text(Format.number(count), color = color, style = MaterialTheme.typography.labelMedium)
  }
}

/** What's connected to the device. It's looked up again whenever something is plugged in or taken out. */
@Composable
private fun rememberDrives(): List<Folders.Space> {
  val context = LocalContext.current
  val drives by produceState(emptyList<Folders.Space>(), context) {
    val changes = Channel<Unit>(Channel.CONFLATED).apply { trySend(Unit) }
    val receiver = object : BroadcastReceiver() {
      override fun onReceive(context: Context, intent: Intent) {
        changes.trySend(Unit)
      }
    }
    val filter = IntentFilter().apply {
      listOf(Intent.ACTION_MEDIA_MOUNTED, Intent.ACTION_MEDIA_UNMOUNTED, Intent.ACTION_MEDIA_REMOVED, Intent.ACTION_MEDIA_BAD_REMOVAL, Intent.ACTION_MEDIA_EJECT).forEach(::addAction)
      addDataScheme("file")
    }
    ContextCompat.registerReceiver(context, receiver, filter, ContextCompat.RECEIVER_NOT_EXPORTED)
    try {
      for (change in changes) {
        value = withContext(Dispatchers.IO) { Folders.drives(context) }
        delay(500)
      }
    } finally {
      context.unregisterReceiver(receiver)
    }
  }
  return drives
}

/** Free space on the device and on everything that's connected to it. A touch opens the phone's own page about it. */
@Composable
fun StorageRow(app: AppModel, modifier: Modifier = Modifier) {
  val context = LocalContext.current
  val settings by app.settings.state.collectAsStateWithLifecycle()
  val space by produceState<Folders.Space?>(null, settings.downloadFolderPath) {
    while (true) {
      value = withContext(Dispatchers.IO) { Folders.space(context, Environment.getExternalStorageDirectory().path) }?.let { if (Swirl.demoIsForStores) it.copy(free = 128_000_000_000, total = 256_000_000_000) else it }
      delay(60_000)
    }
  }
  val label = stringResource(R.string.storage_open)
  val all = listOfNotNull(space) + rememberDrives()
  Column(modifier.fillMaxWidth(), Arrangement.spacedBy(if (isMaterial) 16.dp else 8.dp)) {
    all.forEach { shown -> if (isMaterial) MaterialStorage(shown, label) { Folders.openStorage(context) } else AppleStorage(shown, label) { Folders.openStorage(context) } }
  }
}

/** How much is free, or only that it's there. */
@Composable
private fun room(space: Folders.Space) = if (space.total > 0) stringResource(R.string.free_space, Format.bytes(space.free)) else stringResource(R.string.connected)

@Composable
private fun MaterialStorage(space: Folders.Space, label: String, open: () -> Unit) {
  val isTight = space.free.toDouble() / space.total < 0.1
  Column(Modifier.fillMaxWidth().clickable(onClickLabel = label, role = Role.Button, onClick = open), Arrangement.spacedBy(8.dp)) {
    Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
      Icon(painterResource(R.drawable.ic_sign_drive), null, Modifier.size(20.dp), MaterialTheme.colorScheme.onSurfaceVariant)
      Text(space.name, Modifier.weight(1f), style = MaterialTheme.typography.labelLarge, maxLines = 2, overflow = TextOverflow.Ellipsis)
      Text(room(space), color = MaterialTheme.colorScheme.onSurfaceVariant, style = MaterialTheme.typography.bodyMedium)
    }
    if (space.total > 0) LinearProgressIndicator(
      { 1 - (space.free.toDouble() / space.total).toFloat() }, Modifier.fillMaxWidth(), if (isTight) LocalStatusColors.current.warning else MaterialTheme.colorScheme.primary,
      MaterialTheme.colorScheme.surfaceVariant, drawStopIndicator = {})
  }
}

// Swirl's own look: the iPad's sidebar, and the bar that takes its place when there's no room for one

/** How wide the sidebar is on an iPad. */
val sidebarWidth = 280.dp
/** How much room the tabs take at the top, with the space around them. */
val topTabsRoom = 52.dp

/**
 * The iPad's: the sections, then every filter, label and tracker, and the free space at the end.
 * @param edge What's left free at its end, which is more where that's a fold.
 */
@Composable
fun AppleSidebar(app: AppModel, close: () -> Unit, width: Dp = sidebarWidth, edge: Dp = pageMargin, chose: () -> Unit = {}) {
  val state by app.transfers.state.collectAsStateWithLifecycle()
  val feeds by app.swirl.feeds.state.collectAsStateWithLifecycle()
  val media by app.swirl.media.items.collectAsStateWithLifecycle()
  var closed by rememberSaveable { mutableStateOf(emptySet<String>()) }
  val categories = categoriesOf(app)
  val isInTransfers = app.tab == Tab.transfers
  val back = if (LocalIsDark.current) MaterialTheme.colorScheme.surfaceContainerLow else Color(0xFFE5E9ED)

  fun filter(filter: Filter) {
    app.filter = filter
    if (!isInTransfers) app.show(Tab.transfers)
    chose()
  }
  @Composable
  fun Section(name: String, title: Int) = SidebarTitle(stringResource(title), name !in closed) { closed = if (name in closed) closed - name else closed + name }

  Column(Modifier.width(width).fillMaxHeight().background(back).pointerInput(Unit) { detectTapGestures {} }.windowInsetsPadding(WindowInsets.safeDrawing.only(WindowInsetsSides.Top + WindowInsetsSides.Start))) {
    // The round button is a little smaller than what can be touched of it.
    Box(Modifier.fillMaxWidth().height(60.dp).padding(end = edge - 2.dp), Alignment.CenterEnd) {
      HeaderButtons { ActionIcon(R.drawable.ic_line_sidebar, stringResource(R.string.hide_sidebar), act = close) }
    }
    Box(Modifier.weight(1f)) {
      LazyColumn(Modifier.fillMaxSize(), contentPadding = PaddingValues(start = pageMargin, end = edge, top = 4.dp, bottom = 24.dp)) {
        items(Tab.entries, { it.name }) { tab ->
          val count = when (tab) {
            Tab.media -> media.count { it.isActive }
            Tab.feeds -> feeds.unread
            else -> 0
          }
          SidebarRow(tab.icon, stringResource(tab.title), count, app.tab == tab && (tab != Tab.transfers || app.filter == Filter.Kind.All)) {
            if (tab == Tab.transfers) app.filter = Filter.Kind.All
            app.show(tab)
            chose()
          }
        }
        item("transfers title") { Section("transfers", R.string.transfers) }
        if ("transfers" !in closed) items(Filter.Kind.entries.drop(1), { "filter " + it.name }) { kind ->
          SidebarRow(kind.sign, stringResource(kind.title), state.torrents.count(kind::matches), isInTransfers && app.filter == kind, Modifier.animateItem()) { filter(kind) }
        }
        if (categories.isNotEmpty()) item("categories title") { Section("categories", R.string.categories) }
        if ("categories" !in closed) items(categories, { "category " + it.id }) { category ->
          SidebarRow(
            R.drawable.ic_line_folder, category.name, state.torrents.count { it.category == category.id }, isInTransfers && app.filter == Filter.Category(category.id), Modifier.animateItem(),
          ) { filter(Filter.Category(category.id)) }
        }
        if (state.labels.isNotEmpty()) item("labels title") { Section("labels", R.string.labels) }
        if ("labels" !in closed) items(state.labels, { "label " + it.name }) { label ->
          SidebarRow(R.drawable.ic_line_tag, label.name, label.count, isInTransfers && app.filter == Filter.Label(label.name), Modifier.animateItem()) { filter(Filter.Label(label.name)) }
        }
        if (state.trackers.isNotEmpty()) item("trackers title") { Section("trackers", R.string.trackers) }
        if ("trackers" !in closed) items(state.trackers.take(12), { "tracker " + it.host }) { tracker ->
          SidebarRow(R.drawable.ic_tracker, tracker.host, tracker.count, isInTransfers && app.filter == Filter.Tracker(tracker.host), Modifier.animateItem()) { filter(Filter.Tracker(tracker.host)) }
        }
      }
      // What scrolls past the end fades out above the card, instead of being cut by it.
      Box(Modifier.align(Alignment.BottomCenter).fillMaxWidth().height(24.dp).background(Brush.verticalGradient(listOf(back.copy(alpha = 0f), back))))
    }
    // It ends where the row beside it does.
    StorageRow(app, Modifier.padding(start = pageMargin, end = edge, bottom = barEnd()))
  }
}

@Composable
private fun SidebarTitle(title: String, isOpen: Boolean, toggle: () -> Unit) {
  val turn by animateFloatAsState(if (isOpen) 90f else 0f, Springs.light(), label = "open")
  val state = stringResource(if (isOpen) R.string.expanded else R.string.collapsed)
  Row(
    Modifier.fillMaxWidth().padding(top = 8.dp).clickable(null, null, role = Role.Button, onClick = toggle).semantics { heading(); stateDescription = state }.heightIn(min = 48.dp).padding(horizontal = 16.dp),
    Arrangement.spacedBy(8.dp), Alignment.CenterVertically,
  ) {
    Text(title, Modifier.weight(1f), MaterialTheme.colorScheme.onSurfaceVariant, style = MaterialTheme.typography.titleMedium.copy(fontWeight = FontWeight.Medium))
    Icon(painterResource(R.drawable.ic_chevron_right), null, Modifier.size(24.dp).rotate(turn), MaterialTheme.colorScheme.onSurfaceVariant)
  }
}

@Composable
private fun SidebarRow(icon: Int, title: String, count: Int, isChosen: Boolean, modifier: Modifier = Modifier, open: () -> Unit) {
  val haptics = LocalHaptics.current
  val interaction = remember { MutableInteractionSource() }
  val colors = MaterialTheme.colorScheme
  Row(
    modifier.fillMaxWidth().sinks(interaction).heightIn(min = 48.dp).background(if (isChosen) colors.primary else Color.Transparent, CircleShape).clickable(interaction, null, role = Role.Tab) {
      if (!isChosen) haptics.select()
      open()
    }.semantics { selected = isChosen }.padding(horizontal = 16.dp, vertical = 8.dp),
    Arrangement.spacedBy(12.dp), Alignment.CenterVertically,
  ) {
    Box(Modifier.width(28.dp), Alignment.Center) { Icon(painterResource(icon), null, Modifier.size(24.dp), if (isChosen) colors.onPrimary else colors.primary) }
    Text(title, Modifier.weight(1f), if (isChosen) colors.onPrimary else colors.onSurface, style = MaterialTheme.typography.bodyLarge, maxLines = if (hasLargeText) 2 else 1, overflow = TextOverflow.Ellipsis)
    if (count > 0) Text(
      Format.number(count), color = if (isChosen) colors.onPrimary else colors.onSurfaceVariant, style = MaterialTheme.typography.bodyLarge.copy(fontFeatureSettings = "tnum"))
  }
}

/** The sections as words on a piece of glass at the top, with a lens that moves to the chosen one. */
@Composable
fun TopTabs(chosen: Tab, badges: Map<Tab, Int>, backdrop: Backdrop, modifier: Modifier = Modifier, openSidebar: () -> Unit, choose: (Tab) -> Unit) {
  val haptics = LocalHaptics.current
  val glow = rememberTouchGlow()
  val places = remember { mutableStateMapOf<Tab, Rect>() }
  val lens = lensColor()
  val place = places[chosen]
  // It's in its place from the start, and only moves after that.
  var isSettled by remember { mutableStateOf(false) }
  LaunchedEffect(place != null) {
    withFrameNanos {}
    isSettled = place != null
  }
  val left by animateFloatAsState(place?.left ?: 0f, if (isSettled) Springs.medium() else snap(), label = "left")
  val right by animateFloatAsState(place?.right ?: 0f, if (isSettled) Springs.medium() else snap(), label = "right")
  Row(
    modifier.height(48.dp).lightsUpWhenTouched(glow).appleGlass(backdrop, glow).padding(horizontal = 4.dp).selectableGroup(), verticalAlignment = Alignment.CenterVertically,
  ) {
    // The bar has one height, so its words don't follow the largest text sizes.
    val density = LocalDensity.current
    CompositionLocalProvider(LocalDensity provides Density(density.density, density.fontScale.coerceAtMost(1.15f))) {
      Box(Modifier.size(48.dp).clickable(null, null, role = Role.Button, onClick = openSidebar), Alignment.Center) {
        Icon(painterResource(R.drawable.ic_line_sidebar), stringResource(R.string.show_sidebar), Modifier.size(24.dp))
      }
      Row(Modifier.weight(1f, fill = false).horizontalScroll(rememberScrollState()).drawBehind {
        if (place != null) drawRoundRect(lens, Offset(left, 4.dp.toPx()), Size((right - left).coerceAtLeast(0f), size.height - 8.dp.toPx()), CornerRadius(size.height / 2))
      }) {
        Tab.entries.forEach { tab ->
          val isChosen = tab == chosen
          val color by animateColorAsState(if (isChosen) MaterialTheme.colorScheme.primary else MaterialTheme.colorScheme.onSurface, Springs.light(), label = "tab")
          Box(
            Modifier.height(48.dp).onGloballyPositioned { places[tab] = it.boundsInParent() }.selectable(isChosen, null, null, role = Role.Tab) {
              if (!isChosen) haptics.select()
              choose(tab)
            }.padding(horizontal = 16.dp), Alignment.Center,
          ) {
            Row(horizontalArrangement = Arrangement.spacedBy(4.dp), verticalAlignment = Alignment.CenterVertically) {
              Text(stringResource(tab.title), color = color, style = MaterialTheme.typography.bodyLarge.copy(fontWeight = FontWeight.Medium), maxLines = 1)
              badges[tab]?.takeIf { it > 0 }?.let { TabBadge(it) }
            }
          }
        }
      }
    }
  }
}

/** The same on a card, with the bar in grey until there's hardly any room left. */
@Composable
private fun AppleStorage(space: Folders.Space, label: String, open: () -> Unit) {
  val interaction = remember { MutableInteractionSource() }
  val isTight = space.free.toDouble() / space.total < 0.05
  val status = LocalStatusColors.current
  Column(
    Modifier.fillMaxWidth().sinks(interaction).paper(RoundedCornerShape(20.dp)).clickable(interaction, null, onClickLabel = label, role = Role.Button, onClick = open).padding(16.dp),
    Arrangement.spacedBy(8.dp)) {
    Row(horizontalArrangement = Arrangement.spacedBy(8.dp), verticalAlignment = Alignment.CenterVertically) {
      Icon(painterResource(R.drawable.ic_sign_drive), null, Modifier.size(20.dp))
      Text(space.name, Modifier.weight(1f), style = MaterialTheme.typography.bodyMedium, maxLines = if (hasLargeText) 3 else 1, overflow = TextOverflow.Ellipsis)
      Icon(painterResource(R.drawable.ic_chevron_right), null, Modifier.size(20.dp), MaterialTheme.colorScheme.outline)
    }
    if (space.total > 0) Bar(1 - space.free.toDouble() / space.total, if (isTight) status.warning else status.resting)
    // Android's name for its own storage is too long to have anything beside it.
    Text(room(space), color = MaterialTheme.colorScheme.onSurfaceVariant, style = MaterialTheme.typography.bodySmall.copy(fontFeatureSettings = "tnum"))
  }
}
