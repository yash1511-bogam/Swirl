package app.bitrig.swirl.ui.detail

import androidx.compose.foundation.background
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.FilledTonalButton
import androidx.compose.material3.FilledTonalIconButton
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.res.pluralStringResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import app.bitrig.swirl.R
import app.bitrig.swirl.engine.Peer
import app.bitrig.swirl.engine.Torrent
import app.bitrig.swirl.engine.Tracker
import app.bitrig.swirl.feel.LocalHaptics
import app.bitrig.swirl.system.Format
import app.bitrig.swirl.ui.AppModel
import app.bitrig.swirl.ui.parts.Bar
import app.bitrig.swirl.ui.parts.Centered
import app.bitrig.swirl.ui.parts.Empty
import app.bitrig.swirl.ui.parts.Group
import app.bitrig.swirl.ui.parts.TextDialog
import app.bitrig.swirl.ui.parts.readable
import app.bitrig.swirl.ui.theme.LocalStatusColors
import app.bitrig.swirl.ui.transfers.Speed

/** "192.0.2.1:51413" or "[2001:db8::1]:51413", taken apart. */
internal fun address(text: String): Pair<String, Int>? {
  val port = text.trim().substringAfterLast(':', "").toIntOrNull()?.takeIf { it in 1..65535 } ?: return null
  val host = text.trim().substringBeforeLast(':').trim('[', ']')
  return if (host.isEmpty()) null else host to port
}

@Composable
fun PeersSection(app: AppModel, torrent: Torrent, peers: List<Peer>) {
  var isAdding by remember { mutableStateOf(false) }
  val status = LocalStatusColors.current
  SectionList {
    item {
      Row(Modifier.readable(), Arrangement.spacedBy(8.dp), Alignment.CenterVertically) {
        Text(
          peers.count { it.isSeed }.let { pluralStringResource(R.plurals.connected_seeds, it, peers.size, it) }, Modifier.weight(1f).padding(start = 8.dp), MaterialTheme.colorScheme.onSurfaceVariant,
          style = MaterialTheme.typography.bodyMedium)
        FilledTonalButton({ isAdding = true }, enabled = torrent.activity.isActive) { Text(stringResource(R.string.add_peer_dots)) }
      }
    }
    if (peers.isEmpty()) item {
      Centered(56.dp) { Empty(stringResource(R.string.no_peers), stringResource(if (torrent.activity.isActive) R.string.looking_for_peers else R.string.peers_when_active), icon = R.drawable.ic_group) }
    } else item {
      Group(modifier = Modifier.readable(), footer = stringResource(R.string.flags_help)) {
        peers.forEach { peer ->
          row {
            Column(Modifier.padding(horizontal = 16.dp, vertical = 12.dp).semantics(mergeDescendants = true) {}, Arrangement.spacedBy(8.dp)) {
              Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                if (peer.isEncrypted) Icon(painterResource(R.drawable.ic_lock), stringResource(R.string.encrypted), Modifier.size(15.dp), MaterialTheme.colorScheme.outline)
                Text(peer.client, Modifier.weight(1f), style = MaterialTheme.typography.titleSmall, maxLines = 1, overflow = TextOverflow.Ellipsis)
                if (peer.downloadRate >= 1) Speed(R.drawable.ic_arrow_down, peer.downloadRate, status.download, stringResource(R.string.download_speed))
                if (peer.uploadRate >= 1) Speed(R.drawable.ic_arrow_up, peer.uploadRate, status.upload, stringResource(R.string.upload_speed))
              }
              Row(horizontalArrangement = Arrangement.spacedBy(12.dp)) {
                Text(peer.place, Modifier.weight(1f), MaterialTheme.colorScheme.onSurfaceVariant, style = MaterialTheme.typography.bodySmall, fontFamily = FontFamily.Monospace)
                Text(peer.flags, color = MaterialTheme.colorScheme.outline, style = MaterialTheme.typography.bodySmall, fontFamily = FontFamily.Monospace)
              }
              Bar(peer.progress, if (peer.isSeed) status.upload else status.download)
            }
          }
        }
      }
    }
  }
  if (isAdding) TextDialog(
    stringResource(R.string.add_peer), "", stringResource(R.string.address), stringResource(R.string.add), { isAdding = false }, stringResource(R.string.add_peer_detail), "192.168.1.20:51413",
    { address(it) != null }) { text ->
    isAdding = false
    address(text)?.let { (host, port) -> app.transfers.addPeer(torrent.id, host, port) }
  }
}

private val trackerAddress = Regex("^(https?|udp)://[^\\s/]+.*", RegexOption.IGNORE_CASE)

@Composable
fun TrackersSection(app: AppModel, torrent: Torrent, trackers: List<Tracker>) {
  val haptics = LocalHaptics.current
  var new by remember { mutableStateOf("") }
  fun add() {
    val url = new.trim()
    if (!trackerAddress.matches(url)) return haptics.failure()
    haptics.success()
    app.transfers.addTracker(torrent.id, url)
    new = ""
  }
  SectionList {
    item {
      Row(Modifier.readable(), Arrangement.spacedBy(8.dp), Alignment.CenterVertically) {
        OutlinedTextField(
          new, { new = it }, Modifier.weight(1f), label = { Text(stringResource(R.string.add_tracker)) }, placeholder = { Text("udp://tracker.example.org:1337/announce", maxLines = 1) },
          singleLine = true, shape = MaterialTheme.shapes.large,
          trailingIcon = { if (new.isNotEmpty()) IconButton(::add) { Icon(painterResource(R.drawable.ic_add), stringResource(R.string.add)) } },
          keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Uri, imeAction = ImeAction.Done), keyboardActions = KeyboardActions(onDone = { add() }))
        FilledTonalIconButton({ app.transfers.reannounce(setOf(torrent.id)) }, enabled = torrent.activity.isActive) {
          Icon(painterResource(R.drawable.ic_refresh), stringResource(R.string.ask_trackers))
        }
      }
    }
    if (trackers.isEmpty()) item {
      Centered(80.dp) { Empty(stringResource(R.string.no_trackers), if (torrent.isPrivate) "" else stringResource(R.string.no_trackers_detail), icon = R.drawable.ic_tracker) }
    } else item {
      Group(modifier = Modifier.readable()) { trackers.forEach { tracker -> row { TrackerRow(tracker, { app.copy(tracker.url) }) { app.transfers.removeTracker(torrent.id, tracker.url) } } } }
    }
  }
}

@Composable
private fun TrackerRow(tracker: Tracker, copy: () -> Unit, remove: () -> Unit) {
  var hasMenu by remember { mutableStateOf(false) }
  val status = LocalStatusColors.current
  Row(
    Modifier.fillMaxWidth().combinedClickable(onLongClick = { hasMenu = true }) { hasMenu = true }.padding(start = 16.dp, end = 4.dp, top = 8.dp, bottom = 8.dp),
    Arrangement.spacedBy(12.dp), Alignment.CenterVertically,
  ) {
    Box(Modifier.size(10.dp).clip(CircleShape).background(when (tracker.state) {
      Tracker.State.working -> status.upload
      Tracker.State.updating -> status.warning
      Tracker.State.failed -> status.error
      else -> status.resting
    }))
    Column(Modifier.weight(1f)) {
      Text(tracker.url.substringAfter("://").substringBefore('/').substringBeforeLast(':'), style = MaterialTheme.typography.bodyLarge, maxLines = 1, overflow = TextOverflow.Ellipsis)
      Text(summary(tracker), color = if (tracker.state == Tracker.State.failed) status.error else MaterialTheme.colorScheme.onSurfaceVariant, style = MaterialTheme.typography.bodySmall)
    }
    Text(stringResource(R.string.tier, tracker.tier + 1), color = MaterialTheme.colorScheme.outline, style = MaterialTheme.typography.labelMedium)
    Box {
      IconButton({ hasMenu = true }) { Icon(painterResource(R.drawable.ic_more), stringResource(R.string.more), tint = MaterialTheme.colorScheme.onSurfaceVariant) }
      DropdownMenu(hasMenu, { hasMenu = false }, shape = MaterialTheme.shapes.large) {
        DropdownMenuItem({ Text(stringResource(R.string.copy_url)) }, { hasMenu = false; copy() }, leadingIcon = { Icon(painterResource(R.drawable.ic_copy), null) })
        DropdownMenuItem(
          { Text(stringResource(R.string.remove_tracker), color = MaterialTheme.colorScheme.error) }, { hasMenu = false; remove() },
          leadingIcon = { Icon(painterResource(R.drawable.ic_delete), null, tint = MaterialTheme.colorScheme.error) })
      }
    }
  }
}

@Composable
private fun summary(tracker: Tracker): String = when (tracker.state) {
  Tracker.State.notContacted -> stringResource(R.string.not_contacted)
  Tracker.State.updating -> stringResource(R.string.announcing)
  Tracker.State.disabled -> stringResource(R.string.disabled)
  Tracker.State.failed -> tracker.message ?: stringResource(R.string.tracker_failed)
  Tracker.State.working -> listOfNotNull(
    tracker.seeders?.let { pluralStringResource(R.plurals.seeds_count, it, it) }, tracker.leechers?.let { pluralStringResource(R.plurals.leechers_count, it, it) },
    pluralStringResource(R.plurals.peers_received, tracker.peersReceived, tracker.peersReceived), tracker.responseTime?.let { stringResource(R.string.milliseconds, (it * 1000).toInt()) },
    tracker.nextAnnounce?.takeIf { it > System.currentTimeMillis() / 1000.0 }?.let { stringResource(R.string.next_announce, Format.agoInside(it)) }).joinToString(" · ")
}
