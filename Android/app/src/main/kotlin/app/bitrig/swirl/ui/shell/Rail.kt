package app.bitrig.swirl.ui.shell

import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.WindowInsetsSides
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxWidth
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
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Badge
import androidx.compose.material3.BadgedBox
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.FloatingActionButton
import androidx.compose.material3.Icon
import androidx.compose.material3.LinearProgressIndicator
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.NavigationRailItem
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.produceState
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.selected
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import app.bitrig.swirl.R
import app.bitrig.swirl.feel.LocalHaptics
import app.bitrig.swirl.store.Tab
import app.bitrig.swirl.system.Folders
import app.bitrig.swirl.system.Format
import app.bitrig.swirl.ui.AppModel
import app.bitrig.swirl.ui.Filter
import app.bitrig.swirl.ui.parts.LayeredArrow
import app.bitrig.swirl.ui.parts.SectionTitle
import app.bitrig.swirl.ui.parts.icon
import app.bitrig.swirl.ui.parts.logo
import app.bitrig.swirl.ui.parts.shortTitle
import app.bitrig.swirl.ui.parts.title
import app.bitrig.swirl.ui.theme.LocalStatusColors
import kotlinx.coroutines.Dispatchers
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
      Modifier.verticalScroll(rememberScrollState()).padding(8.dp).width(80.dp), Arrangement.spacedBy(if (isLow) 0.dp else 8.dp), Alignment.CenterHorizontally,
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

/** Everything the Mac app's sidebar has, for large screens. */
@Composable
fun Sidebar(app: AppModel, choices: List<PlusChoice>) {
  val state by app.transfers.state.collectAsStateWithLifecycle()
  val feeds by app.swirl.feeds.state.collectAsStateWithLifecycle()
  val cloud by app.swirl.cloud.state.collectAsStateWithLifecycle()
  val media by app.swirl.media.items.collectAsStateWithLifecycle()
  Column(
    Modifier.width(276.dp).fillMaxHeight().background(MaterialTheme.colorScheme.surfaceContainerLow).windowInsetsPadding(WindowInsets.safeDrawing.only(WindowInsetsSides.Vertical + WindowInsetsSides.Start)),
  ) {
    Row(Modifier.padding(horizontal = 20.dp, vertical = 12.dp), Arrangement.spacedBy(12.dp), Alignment.CenterVertically) {
      LayeredArrow(34.dp)
      Text(stringResource(R.string.app_name), Modifier.weight(1f), style = MaterialTheme.typography.titleLargeEmphasized)
      AddButton(choices)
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
      item { Item(R.drawable.ic_video_library, stringResource(R.string.video_audio), media.size, app.tab == Tab.media) { app.show(Tab.media) } }
      item { Item(R.drawable.ic_cloud, stringResource(R.string.cloud_storage), 0, app.tab == Tab.cloud && app.pages.isEmpty()) { app.show(Tab.cloud) } }
      items(cloud.accounts) { account -> Item(account.provider.logo, account.name, 0, "cloud/${account.id}/" in app.pages, true) { app.show(Tab.cloud, "cloud/${account.id}/") } }
      item { Item(R.drawable.ic_rss, stringResource(R.string.all_feeds), feeds.unread, app.tab == Tab.feeds) { app.show(Tab.feeds) } }
      item { Item(R.drawable.ic_settings, stringResource(R.string.settings), 0, app.tab == Tab.settings) { app.show(Tab.settings) } }
      if (state.labels.isNotEmpty()) item { SectionTitle(stringResource(R.string.labels)) }
      items(state.labels) { label ->
        Item(R.drawable.ic_label, label.name, label.count, app.filter == Filter.Label(label.name)) { app.filter = Filter.Label(label.name); app.show(Tab.transfers) }
      }
      if (state.trackers.isNotEmpty()) item { SectionTitle(stringResource(R.string.trackers)) }
      items(state.trackers.take(12)) { tracker ->
        Item(R.drawable.ic_tracker, tracker.host, tracker.count, app.filter == Filter.Tracker(tracker.host)) { app.filter = Filter.Tracker(tracker.host); app.show(Tab.transfers) }
      }
    }
    StorageRow(app, Modifier.padding(horizontal = 24.dp, vertical = 12.dp))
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
    Icon(painterResource(icon), null, Modifier.size(22.dp), if (hasOwnColors) androidx.compose.ui.graphics.Color.Unspecified else color)
    Text(title, Modifier.weight(1f), color, style = MaterialTheme.typography.labelLarge, maxLines = 1, overflow = TextOverflow.Ellipsis)
    if (count > 0) Text(Format.number(count), color = color, style = MaterialTheme.typography.labelMedium)
  }
}

/** Free space where downloads go. */
@Composable
fun StorageRow(app: AppModel, modifier: Modifier = Modifier) {
  val context = LocalContext.current
  val settings by app.settings.state.collectAsStateWithLifecycle()
  val space by produceState<Folders.Space?>(null, settings.downloadFolderPath) {
    while (true) {
      value = withContext(Dispatchers.IO) { Folders.space(context, settings.downloadFolderPath) }
      delay(60_000)
    }
  }
  space?.let { shown ->
    val isTight = shown.free.toDouble() / shown.total < 0.1
    Column(modifier.fillMaxWidth(), Arrangement.spacedBy(8.dp)) {
      Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
        Icon(painterResource(R.drawable.ic_hard_drive), null, Modifier.size(20.dp), MaterialTheme.colorScheme.onSurfaceVariant)
        Text(shown.name, Modifier.weight(1f), style = MaterialTheme.typography.labelLarge, maxLines = 1, overflow = TextOverflow.Ellipsis)
        Text(stringResource(R.string.free_space, Format.bytes(shown.free)), color = MaterialTheme.colorScheme.onSurfaceVariant, style = MaterialTheme.typography.bodyMedium)
      }
      LinearProgressIndicator(
        { 1 - (shown.free.toDouble() / shown.total).toFloat() }, Modifier.fillMaxWidth(), if (isTight) LocalStatusColors.current.warning else MaterialTheme.colorScheme.primary,
        MaterialTheme.colorScheme.surfaceVariant, drawStopIndicator = {})
    }
  }
}

