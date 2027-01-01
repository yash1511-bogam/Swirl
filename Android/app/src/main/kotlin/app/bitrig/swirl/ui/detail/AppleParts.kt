package app.bitrig.swirl.ui.detail

import android.util.Base64
import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.background
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.drawBehind
import androidx.compose.ui.draw.rotate
import androidx.compose.ui.geometry.CornerRadius
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.res.pluralStringResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.ui.state.ToggleableState
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import app.bitrig.swirl.R
import app.bitrig.swirl.engine.Details
import app.bitrig.swirl.engine.Event
import app.bitrig.swirl.engine.FilePriority
import app.bitrig.swirl.engine.Peer
import app.bitrig.swirl.engine.Pieces
import app.bitrig.swirl.engine.SpeedSample
import app.bitrig.swirl.engine.Torrent
import app.bitrig.swirl.engine.TorrentFile
import app.bitrig.swirl.engine.Tracker
import app.bitrig.swirl.engine.TransferPriority
import app.bitrig.swirl.engine.WebSeed
import app.bitrig.swirl.feel.LocalHaptics
import app.bitrig.swirl.feel.Springs
import app.bitrig.swirl.player.PlayRequest
import app.bitrig.swirl.player.PlayerActivity
import app.bitrig.swirl.system.Folders
import app.bitrig.swirl.system.Format
import app.bitrig.swirl.ui.AppModel
import app.bitrig.swirl.ui.add.Line
import app.bitrig.swirl.ui.categories.AfterwardsCard
import app.bitrig.swirl.ui.categories.CategoryMenuLine
import app.bitrig.swirl.ui.categories.moveFiles
import app.bitrig.swirl.ui.add.MenuItem
import app.bitrig.swirl.ui.add.MenuLine
import app.bitrig.swirl.ui.add.MenuRow
import app.bitrig.swirl.ui.add.Note
import app.bitrig.swirl.ui.add.captionStyle
import app.bitrig.swirl.ui.cloud.checkTitle
import app.bitrig.swirl.ui.parts.Bar
import app.bitrig.swirl.ui.parts.Centered
import app.bitrig.swirl.ui.parts.DropdownMenu
import app.bitrig.swirl.ui.parts.Empty
import app.bitrig.swirl.ui.parts.LocalMayChange
import app.bitrig.swirl.ui.parts.TextDialog
import app.bitrig.swirl.ui.parts.TriStateCheckbox
import app.bitrig.swirl.ui.parts.card
import app.bitrig.swirl.ui.parts.fileIcon
import app.bitrig.swirl.ui.parts.icon
import app.bitrig.swirl.ui.parts.isPlayable
import app.bitrig.swirl.ui.parts.paper
import app.bitrig.swirl.ui.parts.readable
import app.bitrig.swirl.ui.settings.WaitingCard
import app.bitrig.swirl.ui.parts.title
import app.bitrig.swirl.ui.shell.rememberFolderPicker
import app.bitrig.swirl.ui.theme.LocalStatusColors
import app.bitrig.swirl.ui.transfers.LabelChoices
import app.bitrig.swirl.ui.transfers.MenuBack
import app.bitrig.swirl.ui.transfers.MenuFolder
import app.bitrig.swirl.ui.transfers.NewLabelDialog
import app.bitrig.swirl.ui.transfers.SendingLine
import app.bitrig.swirl.ui.transfers.Speed
import app.bitrig.swirl.ui.transfers.SpeedLines
import app.bitrig.swirl.ui.transfers.cloudSeedingDetails
import app.bitrig.swirl.ui.transfers.followFinger
import java.io.File
import kotlin.math.max
import kotlin.math.min
import kotlin.math.roundToInt

// The six parts of a transfer in Swirl's own look, laid out as in iOS/App/Detail.

// General

@Composable
internal fun GeneralPart(app: AppModel, torrent: Torrent, details: Details) {
  val context = LocalContext.current
  val haptics = LocalHaptics.current
  val ids = setOf(torrent.id)
  val store = app.transfers
  var isNaming by remember { mutableStateOf(false) }
  val pickFolder = rememberFolderPicker(app, server = true) { path -> if (path != null) app.moveFiles(ids, path) }
  val accent = MaterialTheme.colorScheme.primary
  val rights = transferRights(app)
  val lookOnly = lookOnlyWords(app, rights)

  PartList(24.dp) {
    lookOnly?.let { words -> item("look only") { Note(words, Modifier.readable()) } }
    torrent.waitReason?.let { reason -> item("why it waits") { WaitingCard(app, reason) } }
    item {
      InfoCard(stringResource(R.string.transfer)) {
        row { Fact(stringResource(R.string.size), if (torrent.hasMetadata) Format.bytes(torrent.wantedSize) else stringResource(R.string.unknown)) }
        if (torrent.hasMetadata && torrent.totalSize != torrent.wantedSize) row { Fact(stringResource(R.string.total_size), Format.bytes(torrent.totalSize)) }
        row { Fact(stringResource(R.string.downloaded), Format.bytes(torrent.downloadedTotal)) }
        row { Fact(stringResource(R.string.uploaded), Format.bytes(torrent.uploadedTotal)) }
        row { Fact(stringResource(R.string.ratio), Format.ratio(torrent.ratio)) }
        row { Fact(stringResource(R.string.availability), Format.ratio(torrent.availability)) }
        // The upload half of a transfer to the cloud.
        torrent.sending?.let { sending ->
          row {
            Column(Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 12.dp), Arrangement.spacedBy(8.dp)) {
              Text(stringResource(R.string.upload_to_cloud), Modifier.clearAndSetSemantics {}, style = MaterialTheme.typography.bodyLarge)
              SendingLine(sending)
            }
          }
        }
        if (details.wastedBytes > 0) row { Fact(stringResource(R.string.wasted), pluralStringResource(R.plurals.wasted_detail, details.hashFailures, Format.bytes(details.wastedBytes), details.hashFailures)) }
      }
    }
    item {
      InfoCard(stringResource(R.string.options)) {
        row {
          val now = TransferPriority.of(torrent.priority)
          MenuRow(stringResource(R.string.priority), {
            Icon(painterResource(now.icon), null, Modifier.size(22.dp))
            Text(stringResource(now.title), style = MaterialTheme.typography.bodyLarge)
          }, sides = 16.dp, color = accent) { close ->
            TransferPriority.entries.forEach { priority ->
              MenuItem(priority.icon, stringResource(priority.title), priority == now) {
                if (priority != now) haptics.select()
                store.setPriority(ids, priority)
                close()
              }
            }
          }
        }
        row {
          MenuRow(stringResource(R.string.labels), {
            Text(
              torrent.labels.joinToString(", ").ifEmpty { stringResource(R.string.none) }, Modifier.weight(1f, fill = false), textAlign = TextAlign.End, style = MaterialTheme.typography.bodyLarge, maxLines = 1,
              overflow = TextOverflow.Ellipsis)
          }, sides = 16.dp, color = accent) { close ->
            LabelChoices(app, ids) {
              close()
              isNaming = true
            }
          }
        }
        row { CategoryMenuLine(app, torrent) }
        row { SwitchLine(stringResource(R.string.sequential), torrent.isSequential) { store.setSequential(ids, it) } }
        val down = torrent.downloadLimit
        val up = torrent.uploadLimit
        row { SwitchLine(stringResource(R.string.limit_download), down != null) { store.setLimits(torrent.id, if (it) 1_000 * 1024 else null, up) } }
        if (down != null) row { SpeedLimitLine(stringResource(R.string.download_limit), down / 1024) { store.setLimits(torrent.id, it * 1024, up) } }
        row { SwitchLine(stringResource(R.string.limit_upload), up != null) { store.setLimits(torrent.id, down, if (it) 100 * 1024 else null) } }
        if (up != null) row { SpeedLimitLine(stringResource(R.string.upload_limit), up / 1024) { store.setLimits(torrent.id, down, it * 1024) } }
        val ratio = torrent.ratioLimit
        val minutes = torrent.seedTimeLimitMinutes
        row { SwitchLine(stringResource(R.string.stop_at_ratio), ratio != null) { store.setSeedingGoals(torrent.id, if (it) 2.0 else null, minutes) } }
        if (ratio != null) row {
          // Shown right away, because the engine's answer takes a moment and holding the button goes on.
          var tenths by remember(ratio) { mutableIntStateOf((ratio * 10).roundToInt()) }
          StepLine(stringResource(R.string.ratio), Format.ratio(tenths / 10.0), tenths > 1, tenths < 200) {
            tenths = (tenths + it).coerceIn(1, 200)
            store.setSeedingGoals(torrent.id, tenths / 10.0, minutes)
          }
        }
        row { SwitchLine(stringResource(R.string.stop_after_time), minutes != null) { store.setSeedingGoals(torrent.id, ratio, if (it) 24 * 60 else null) } }
        if (minutes != null) row {
          var hours by remember(minutes) { mutableIntStateOf(minutes / 60) }
          StepLine(stringResource(R.string.seeding_time), pluralStringResource(R.plurals.hours_count, hours, hours), hours > 1, hours < 720) {
            hours = (hours + it).coerceIn(1, 720)
            store.setSeedingGoals(torrent.id, ratio, hours * 60)
          }
        }
      }
    }
    if (torrent.afterwards != null) item { AfterwardsCard(app, torrent) }
    item {
      InfoCard(stringResource(R.string.location)) {
        row {
          val cloud = torrent.cloud
          val place = if (cloud != null) (app.swirl.cloud.account(cloud.account)?.name ?: stringResource(R.string.removed_connection)) + (if (cloud.path.isEmpty()) "" else " › " + cloud.path.replace("/", " › "))
          else Folders.title(context, torrent.savePath)
          ActLine(stringResource(R.string.save_to), act = { app.reveal(torrent.id) }) {
            Text(place, Modifier.weight(1f), accent, textAlign = TextAlign.End, style = MaterialTheme.typography.bodyLarge, maxLines = 1, overflow = TextOverflow.MiddleEllipsis)
            Icon(painterResource(R.drawable.ic_open_in_new), null, Modifier.size(18.dp), accent)
          }
        }
        if (torrent.destination == null && rights.controls) row { ActLine(stringResource(R.string.move_files), accent, pickFolder) }
        row { Fact(stringResource(R.string.sort_added), Format.moment(torrent.addedDate)) }
        torrent.completedDate?.let { row { Fact(stringResource(R.string.completed), Format.moment(it)) } }
      }
    }
    item {
      InfoCard(stringResource(R.string.identity)) {
        torrent.infoHashV1?.let { row { HashLine(stringResource(R.string.hash_v1), it, app) } }
        torrent.infoHashV2?.let { row { HashLine(stringResource(R.string.hash_v2), it, app) } }
        torrent.version?.let { row { Fact(stringResource(R.string.format), if (it == "hybrid") stringResource(R.string.format_hybrid) else it.uppercase()) } }
        val pieces = details.pieces
        val length = details.pieceLength
        if (pieces != null && length != null) row { Fact(stringResource(R.string.pieces), "${Format.number(pieces.pieceCount)} × ${Format.bytes(length)}") }
        row { Fact(stringResource(R.string.privacy), stringResource(if (torrent.isPrivate) R.string.private_word else R.string.public_word)) }
        // What it shares, from this device and from the cloud.
        torrent.cloudSeeding?.let { seeding -> row { Fact(stringResource(R.string.shared_with_others), cloudSeedingDetails(seeding)) } }
        details.comment?.takeIf { it.isNotEmpty() }?.let { row { Fact(stringResource(R.string.comment), it) } }
        details.createdBy?.let { row { Fact(stringResource(R.string.created_by), it) } }
        details.creationDate?.let { row { Fact(stringResource(R.string.created), Format.day(it)) } }
      }
    }
  }
  if (isNaming) NewLabelDialog(app, ids) { isNaming = false }
}

/** Touching it copies it. */
@Composable
private fun HashLine(title: String, value: String, app: AppModel) = ActLine(title, act = { app.copy(value) }) {
  Text(
    value, Modifier.weight(1f), MaterialTheme.colorScheme.onSurfaceVariant, textAlign = TextAlign.End, style = captionStyle, fontFamily = FontFamily.Monospace, maxLines = 1,
    overflow = TextOverflow.MiddleEllipsis)
  Icon(painterResource(R.drawable.ic_copy), stringResource(R.string.copy), Modifier.size(20.dp), MaterialTheme.colorScheme.primary)
}

// Files

@Composable
internal fun FilesPart(app: AppModel, torrent: Torrent, files: List<TorrentFile>) {
  val context = LocalContext.current
  val haptics = LocalHaptics.current
  var closed by rememberSaveable { mutableStateOf(emptySet<String>()) }
  var renaming by remember { mutableStateOf<TorrentFile?>(null) }
  // What was changed shows at once, until the engine says the same.
  var changed by remember(files) { mutableStateOf(emptyMap<Int, Int>()) }
  val shown = files.map { file -> changed[file.index]?.let { file.copy(priority = it) } ?: file }
  val priorities = shown.associate { it.index to it.priority }
  val rows = FileNode.tree(shown).rowsWithout(closed)
  val above = LocalPartFrame.current.header
  // Playing reads the file through the server, which takes that from a device that may control it.
  val canControl = LocalMayChange.current

  fun set(indices: List<Int>, priority: FilePriority) {
    changed = changed + indices.associateWith { priority.raw }
    app.transfers.setFilePriorities(torrent.id, indices, priority)
  }

  PartList {
    if (files.isEmpty() || !torrent.hasMetadata) {
      item {
        Centered(above) {
          Empty(
            stringResource(if (torrent.hasMetadata) R.string.no_files else R.string.waiting_metadata), if (torrent.hasMetadata) "" else stringResource(R.string.waiting_metadata_detail),
            icon = R.drawable.ic_line_folder)
        }
      }
      return@PartList
    }
    item("title") {
      PartTitle {
        Text(
          pluralStringResource(R.plurals.files_of, files.size, priorities.values.count { it != 0 }, files.size), Modifier.weight(1f), MaterialTheme.colorScheme.onSurfaceVariant,
          style = MaterialTheme.typography.bodyMedium)
        var isOpen by remember { mutableStateOf(false) }
        Box {
          PartAct(stringResource(R.string.choose_some), isEnabled = LocalMayChange.current) { isOpen = true }
          DropdownMenu(isOpen, { isOpen = false }) {
            MenuItem(R.drawable.ic_line_check_circle, stringResource(R.string.download_all)) {
              isOpen = false
              haptics.switched(true)
              set(files.map { it.index }, FilePriority.normal)
            }
            MenuItem(R.drawable.ic_close, stringResource(R.string.skip_all)) {
              isOpen = false
              haptics.switched(false)
              set(files.map { it.index }, FilePriority.skip)
            }
          }
        }
      }
    }
    itemsIndexed(rows, { _, row -> row.first.id }) { index, (node, depth) ->
      Box(Modifier.readable().animateItem().cardPiece(index, rows.size)) {
        FileLine(
          app, torrent, node, depth, node.indices.mapNotNull { priorities[it] }.toSet(), node.id !in closed, index < rows.lastIndex, { set(node.indices, it) }, { renaming = node.file }) {
          val file = node.file
          if (node.isFolder) closed = if (node.id in closed) closed - node.id else closed + node.id
          else if (file != null) openFile(app, torrent, file, context, canPlay = canControl)
        }
      }
    }
  }
  renaming?.let { file ->
    TextDialog(stringResource(R.string.rename_file), file.name, stringResource(R.string.name), stringResource(R.string.rename), { renaming = null }) {
      renaming = null
      app.transfers.renameFile(torrent.id, file.index, it)
    }
  }
}

/** The rows that show with these folders closed, with how deep each one is. */
private fun List<FileNode>.rowsWithout(closed: Set<String>, depth: Int = 0): List<Pair<FileNode, Int>> =
  flatMap { node -> listOf(node to depth) + if (node.id in closed) emptyList() else node.children.orEmpty().rowsWithout(closed, depth + 1) }

/** A folder or file. It fills up along its own bottom edge, and holding it opens a menu. */
@Composable
private fun FileLine(
  app: AppModel, torrent: Torrent, node: FileNode, depth: Int, states: Set<Int>, isOpen: Boolean, hasLine: Boolean, set: (FilePriority) -> Unit, rename: () -> Unit, open: () -> Unit,
) {
  val context = LocalContext.current
  val haptics = LocalHaptics.current
  val accent = MaterialTheme.colorScheme.primary
  val isWanted = states.any { it != 0 }
  val file = node.file
  val isHere = torrent.destination == null
  // Also while it's on its way to the cloud, and from there once it arrived. A server's only for a device that may control it.
  val mayChange = LocalMayChange.current
  val canPlay = file != null && isPlayable(file.name) && mayChange
  var hasMenu by remember { mutableStateOf(false) }
  var isRanking by remember { mutableStateOf(false) }
  val turn by animateFloatAsState(if (isOpen) 90f else 0f, Springs.light(), label = "open")
  val filled by animateFloatAsState(node.progress.toFloat(), Springs.calm(), label = "filled")
  val folderState = stringResource(if (isOpen) R.string.expanded else R.string.collapsed)

  Box {
    Row(
      Modifier.fillMaxWidth().combinedClickable(onLongClickLabel = stringResource(R.string.more), role = Role.Button, onLongClick = {
        isRanking = false
        hasMenu = true
      }, onClick = open).semantics { if (node.isFolder) stateDescription = folderState }.heightIn(min = 60.dp).padding(start = 4.dp + 20.dp * depth, end = 16.dp, top = 6.dp, bottom = 6.dp),
      verticalAlignment = Alignment.CenterVertically,
    ) {
      TriStateCheckbox(
        if (!isWanted) ToggleableState.Off else if (0 in states) ToggleableState.Indeterminate else ToggleableState.On,
        {
          haptics.switched(!isWanted)
          set(if (isWanted) FilePriority.skip else FilePriority.normal)
        }, Modifier.semantics { contentDescription = node.name })
      Box(Modifier.padding(start = 6.dp).width(28.dp), Alignment.Center) {
        Icon(painterResource(if (node.isFolder) R.drawable.ic_folder else fileIcon(node.name)), null, Modifier.size(24.dp), if (node.isFolder) accent else MaterialTheme.colorScheme.onSurfaceVariant)
      }
      Column(Modifier.weight(1f).padding(start = 12.dp, end = 8.dp), Arrangement.spacedBy(2.dp)) {
        Text(
          node.name, color = if (isWanted) MaterialTheme.colorScheme.onSurface else MaterialTheme.colorScheme.onSurfaceVariant, style = MaterialTheme.typography.bodyLarge, maxLines = 2,
          overflow = TextOverflow.Ellipsis)
        val parts = listOfNotNull(
          Format.bytes(node.length), Format.percent(node.progress).takeIf { isWanted && node.progress < 1 },
          states.singleOrNull()?.let(FilePriority::of)?.takeIf { it != FilePriority.normal }?.let { stringResource(it.title) },
          checkTitle(file?.check)?.let { stringResource(it) })
        Text(parts.joinToString(" · "), color = MaterialTheme.colorScheme.onSurfaceVariant, style = captionStyle)
      }
      if (node.isFolder) Icon(painterResource(R.drawable.ic_chevron_right), null, Modifier.size(22.dp).rotate(turn), MaterialTheme.colorScheme.outline)
      else if (isWanted && node.progress >= 1) Icon(painterResource(R.drawable.ic_check_circle), stringResource(R.string.complete), Modifier.size(24.dp), LocalStatusColors.current.upload)
      else if (isWanted && canPlay) Icon(painterResource(R.drawable.ic_line_play_circle), stringResource(R.string.play), Modifier.size(26.dp), accent)
    }
    if (hasLine) Box(Modifier.align(Alignment.BottomStart)) { Line(60.dp + 20.dp * depth) }
    if (isWanted && node.progress > 0 && node.progress < 1) Box(Modifier.align(Alignment.BottomStart).fillMaxWidth().height(2.dp).drawBehind { drawRect(accent.copy(alpha = 0.55f), size = Size(size.width * filled, size.height)) })
    DropdownMenu(hasMenu, { hasMenu = false }) {
      @Composable
      fun Act(icon: Int, title: String, act: () -> Unit) = MenuItem(icon, title) {
        hasMenu = false
        act()
      }
      fun use(what: (File) -> Unit) { if (file != null) app.findFile(torrent.id, file.path, what) }
      if (isRanking) {
        MenuBack(stringResource(R.string.priority)) { isRanking = false }
        FilePriority.entries.forEach { priority ->
          if (priority == FilePriority.skip) MenuLine()
          MenuItem(if (priority == FilePriority.skip) R.drawable.ic_close else priorityIcon(priority), stringResource(priority.title), states.singleOrNull() == priority.raw) {
            hasMenu = false
            haptics.select()
            set(priority)
          }
        }
      } else {
        if (canPlay) Act(R.drawable.ic_play, stringResource(R.string.play)) { PlayerActivity.open(context, PlayRequest.torrent(torrent.id, file.index, file.name)) }
        if (file != null && file.progress >= 1 && isHere) {
          Act(R.drawable.ic_visibility, stringResource(R.string.open_with)) { use { Folders.openWith(context, it) } }
          Act(R.drawable.ic_line_share, stringResource(R.string.share)) { use { Folders.share(context, listOf(it)) } }
        }
        if (mayChange) MenuFolder(R.drawable.ic_double_up, stringResource(R.string.priority)) { isRanking = true }
        if (file != null) {
          if (mayChange) Act(R.drawable.ic_rename, stringResource(R.string.rename_dots), rename)
          Act(if (isHere) R.drawable.ic_line_folder else R.drawable.ic_cloud, stringResource(if (isHere) R.string.show_in_files else R.string.show_in_cloud)) { app.reveal(torrent.id) }
        }
      }
    }
  }
}

// Peers and trackers

@Composable
internal fun PeersPart(app: AppModel, torrent: Torrent, peers: List<Peer>) {
  var isAdding by remember { mutableStateOf(false) }
  val above = LocalPartFrame.current.header + 32.dp
  PartList {
    item {
      PartTitle {
        Text(
          peers.count { it.isSeed }.let { pluralStringResource(R.plurals.connected_seeds, it, peers.size, it) }, Modifier.weight(1f), MaterialTheme.colorScheme.onSurfaceVariant,
          style = MaterialTheme.typography.bodyMedium)
        PartAct(stringResource(R.string.add_peer_dots), isEnabled = torrent.activity.isActive && LocalMayChange.current) { isAdding = true }
      }
    }
    // Partial seeds (BEP 21) and super seeding (BEP 16): SeedingNote.kt.
    if (hasSeedingNote(torrent, peers)) item { SeedingNote(torrent, peers, Modifier.readable().padding(horizontal = 4.dp)) }
    // Counted by the DHT (BEP 33), only while the trackers don't count the swarm.
    torrent.swarmEstimate?.let { estimate ->
      item {
        Text(
          stringResource(R.string.dht_estimate, estimate.seeds, estimate.peers), Modifier.readable().padding(horizontal = 4.dp).padding(bottom = 8.dp),
          MaterialTheme.colorScheme.onSurfaceVariant, style = captionStyle)
      }
    }
    if (peers.isEmpty()) item {
      Centered(above) { Empty(stringResource(R.string.no_peers), stringResource(if (torrent.activity.isActive) R.string.looking_for_peers else R.string.peers_when_active), icon = R.drawable.ic_line_people) }
    } else {
      item { InfoCard { peers.forEach { peer -> row { PeerBanBox(app, torrent.id, peer) { PeerLine(peer) } } } } }
      item {
        Text(stringResource(R.string.flags_help), Modifier.readable().padding(horizontal = 4.dp).padding(top = 8.dp), MaterialTheme.colorScheme.onSurfaceVariant, textAlign = TextAlign.Center, style = captionStyle)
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

@Composable
private fun PeerLine(peer: Peer) {
  val status = LocalStatusColors.current
  val quiet = MaterialTheme.colorScheme.onSurfaceVariant
  Column(Modifier.fillMaxWidth().semantics(mergeDescendants = true) {}.padding(horizontal = 16.dp, vertical = 12.dp), Arrangement.spacedBy(6.dp)) {
    Row(horizontalArrangement = Arrangement.spacedBy(8.dp), verticalAlignment = Alignment.CenterVertically) {
      if (peer.isEncrypted) Icon(painterResource(R.drawable.ic_lock), stringResource(R.string.encrypted), Modifier.size(14.dp), quiet)
      Text(peer.client, Modifier.weight(1f), style = MaterialTheme.typography.bodyMedium.copy(fontWeight = FontWeight.Medium), maxLines = 1, overflow = TextOverflow.Ellipsis)
      if (peer.downloadRate >= 1) Speed(R.drawable.ic_arrow_down, peer.downloadRate, status.download, stringResource(R.string.download_speed), style = captionStyle)
      if (peer.uploadRate >= 1) Speed(R.drawable.ic_arrow_up, peer.uploadRate, status.upload, stringResource(R.string.upload_speed), style = captionStyle)
    }
    Row(horizontalArrangement = Arrangement.spacedBy(8.dp), verticalAlignment = Alignment.CenterVertically) {
      Text(peer.place, Modifier.weight(1f, fill = false), quiet, style = captionStyle, fontFamily = FontFamily.Monospace, maxLines = 1, overflow = TextOverflow.MiddleEllipsis)
      // Protocol names, the same in every language.
      Text(if (peer.isUTP) "uTP" else "TCP", color = quiet, style = captionStyle, fontFamily = FontFamily.Monospace, maxLines = 1)
      Text(peer.flags, color = MaterialTheme.colorScheme.outline, style = captionStyle, fontFamily = FontFamily.Monospace, maxLines = 1)
      Spacer(Modifier.weight(0.01f))
      Text(Format.percent(peer.progress), color = quiet, style = captionStyle, fontFamily = FontFamily.Monospace, maxLines = 1)
    }
    Bar(peer.progress, if (peer.isSeed) status.upload else status.download)
  }
}

@Composable
internal fun TrackersPart(app: AppModel, torrent: Torrent, trackers: List<Tracker>, webSeeds: List<WebSeed> = emptyList(), webSeedsAreOff: Boolean = false) {
  val haptics = LocalHaptics.current
  var isAdding by remember { mutableStateOf(false) }
  // The tracker whose address is being changed in every transfer.
  var changing by remember { mutableStateOf<Tracker?>(null) }
  val above = LocalPartFrame.current.header + 32.dp
  val rights = transferRights(app)
  PartList {
    item {
      PartTitle {
        PartAct(stringResource(R.string.add_tracker), R.drawable.ic_add, rights.controls) { isAdding = true }
        Spacer(Modifier.weight(1f))
        PartAct(stringResource(R.string.reannounce), R.drawable.ic_refresh, torrent.activity.isActive && rights.controls) {
          haptics.select()
          app.transfers.reannounce(setOf(torrent.id))
        }
      }
    }
    if (trackers.isEmpty()) item {
      Centered(above) { Empty(stringResource(R.string.no_trackers), if (torrent.isPrivate) "" else stringResource(R.string.no_trackers_detail), icon = R.drawable.ic_tracker) }
    } else item {
      Column(Modifier.readable().paper(RoundedCornerShape(20.dp))) {
        trackers.forEachIndexed { index, tracker ->
          // Changing an address everywhere acts on every transfer of the device that's shown: on a server, with the right to manage it.
          TrackerLine(
            tracker, { app.copy(tracker.url) }, change = if (rights.manages) { { changing = tracker } } else null,
            remove = if (rights.controls) { { app.transfers.removeTracker(torrent.id, tracker.url) } } else null)
          if (index < trackers.lastIndex) Line(38.dp)
        }
      }
    }
    // Web servers with the torrent's files: WebSeeds.kt.
    webSeedItems(app, torrent, webSeeds, webSeedsAreOff)
  }
  changing?.let { tracker -> TrackerAddressDialog(app, tracker) { changing = null } }
  if (isAdding) TextDialog(
    stringResource(R.string.add_tracker), "", stringResource(R.string.add_tracker), stringResource(R.string.add), { isAdding = false }, hint = "udp://tracker.example.org:1337/announce",
    isValid = { trackerAddress.matches(it.trim()) }) {
    isAdding = false
    haptics.success()
    app.transfers.addTracker(torrent.id, it)
  }
}

/** Touching it opens what can be done with it. Without `change` or `remove`, it isn't offered. */
@Composable
private fun TrackerLine(tracker: Tracker, copy: () -> Unit, change: (() -> Unit)?, remove: (() -> Unit)?) {
  var hasMenu by remember { mutableStateOf(false) }
  val status = LocalStatusColors.current
  Box {
    Row(
      Modifier.fillMaxWidth().combinedClickable(role = Role.Button, onLongClick = { hasMenu = true }) { hasMenu = true }.heightIn(min = 48.dp).padding(horizontal = 16.dp, vertical = 12.dp),
      Arrangement.spacedBy(12.dp),
    ) {
      Box(Modifier.padding(top = 5.dp).size(10.dp).background(when (tracker.state) {
        Tracker.State.working -> status.upload
        Tracker.State.updating -> status.warning
        Tracker.State.failed -> status.error
        else -> status.resting
      }, CircleShape))
      Column(Modifier.weight(1f), Arrangement.spacedBy(4.dp)) {
        Row(horizontalArrangement = Arrangement.spacedBy(8.dp), verticalAlignment = Alignment.CenterVertically) {
          Text(
            tracker.url.substringAfter("://").substringBefore('/').substringBeforeLast(':'), Modifier.weight(1f), style = MaterialTheme.typography.bodyMedium.copy(fontWeight = FontWeight.Medium), maxLines = 1,
            overflow = TextOverflow.Ellipsis)
          if (tracker.hasLogin) LoginMark()
          Text(stringResource(R.string.tier, tracker.tier + 1), color = MaterialTheme.colorScheme.outline, style = captionStyle)
        }
        Text(
          summary(tracker), color = if (tracker.state == Tracker.State.failed) status.error else MaterialTheme.colorScheme.onSurfaceVariant, style = captionStyle, maxLines = 6, overflow = TextOverflow.Ellipsis)
      }
    }
    DropdownMenu(hasMenu, { hasMenu = false }) {
      MenuItem(R.drawable.ic_link, stringResource(R.string.copy_url)) {
        hasMenu = false
        copy()
      }
      if (change != null) MenuItem(R.drawable.ic_edit, stringResource(R.string.change_tracker_address_dots)) {
        hasMenu = false
        change()
      }
      if (remove != null) MenuItem(R.drawable.ic_line_trash, stringResource(R.string.remove_tracker), isDangerous = true) {
        hasMenu = false
        remove()
      }
    }
  }
}

// Pieces and activity

@Composable
internal fun PiecesPart(torrent: Torrent, pieces: Pieces?) {
  val above = LocalPartFrame.current.header
  PartList(12.dp) {
    if (pieces == null || pieces.pieceCount == 0) {
      item { Centered(above) { Empty(stringResource(R.string.no_pieces), "", icon = R.drawable.ic_line_grid) } }
      return@PartList
    }
    item { PieceCard(pieces) }
    item {
      InfoCard {
        row { Fact(stringResource(R.string.verified), stringResource(R.string.of_amount, Format.number(pieces.verified), Format.number(pieces.pieceCount))) }
        row { Fact(stringResource(R.string.piece_size), Format.bytes(pieces.pieceLength)) }
        row { Fact(stringResource(R.string.pieces_in_progress), Format.number(pieces.downloading.size)) }
        row { Fact(stringResource(R.string.availability), Format.ratio(torrent.availability)) }
      }
    }
  }
}

/** The torrent as a sheet of tiles. A finger on it says what's below. */
@Composable
private fun PieceCard(pieces: Pieces) {
  val have = remember(pieces.have) { runCatching { Base64.decode(pieces.have, Base64.DEFAULT) }.getOrDefault(ByteArray(0)) }
  var touched by remember { mutableStateOf<Int?>(null) }
  val color = LocalStatusColors.current.download
  val rest = MaterialTheme.colorScheme.onSurfaceVariant
  fun has(piece: Int) = piece / 8 < have.size && have[piece / 8].toInt() and (0x80 shr piece % 8) != 0
  Column(Modifier.readable().paper().padding(16.dp), Arrangement.spacedBy(12.dp)) {
    val words = touched?.takeIf { it < pieces.pieceCount }?.let { piece ->
      val copies = pieces.availability.getOrElse(piece) { 0 }
      val part = pieces.downloading[piece]
      val state = if (has(piece)) stringResource(R.string.verified) else if (part != null) Format.percent(part) else stringResource(R.string.missing)
      stringResource(R.string.piece_number, piece + 1) + " · " + state + " · " + pluralStringResource(R.plurals.copies, copies, copies)
    } ?: stringResource(R.string.of_amount, Format.number(pieces.verified), Format.number(pieces.pieceCount))
    Text(words, style = MaterialTheme.typography.titleMedium.copy(fontFeatureSettings = "tnum"))
    PieceMap(pieces, ::has, touched, color, rest) { touched = it }
    Row(horizontalArrangement = Arrangement.spacedBy(16.dp)) {
      Swatch(color, stringResource(R.string.verified))
      Swatch(color.copy(alpha = COMING), stringResource(R.string.downloading))
      Swatch(rest.copy(alpha = MISSING), stringResource(R.string.missing))
    }
  }
}

@Composable
private fun Swatch(color: Color, title: String) = Row(horizontalArrangement = Arrangement.spacedBy(4.dp), verticalAlignment = Alignment.CenterVertically) {
  Box(Modifier.size(12.dp).background(color, RoundedCornerShape(3.dp)))
  Text(title, color = MaterialTheme.colorScheme.onSurfaceVariant, style = captionStyle)
}

private const val MOST_TILES = 600

/** Large torrents share a tile between several pieces, so that each one stays big enough to see. */
@Composable
private fun PieceMap(pieces: Pieces, has: (Int) -> Boolean, touched: Int?, color: Color, rest: Color, touch: (Int?) -> Unit) = BoxWithConstraints(Modifier.fillMaxWidth()) {
  val haptics = LocalHaptics.current
  val ink = MaterialTheme.colorScheme.onSurface
  val back = card
  val count = min(pieces.pieceCount, MOST_TILES)
  val columns = max((maxWidth / 12.dp).toInt(), 1)
  val tile: Dp = maxWidth / columns
  val side = with(LocalDensity.current) { tile.toPx() }
  val spoken = pluralStringResource(R.plurals.pieces_verified, pieces.pieceCount, pieces.verified, pieces.pieceCount)
  val now by rememberUpdatedState(touched)
  Canvas(
    Modifier.fillMaxWidth().height(tile * ((count + columns - 1) / columns)).semantics { contentDescription = spoken }.pointerInput(count, columns, side, pieces.pieceCount) {
      followFinger { at ->
        if (at == null) return@followFinger touch(null)
        val index = min(max((at.y / side).toInt(), 0) * columns + (at.x / side).toInt().coerceIn(0, columns - 1), count - 1)
        val piece = min((index.toDouble() * pieces.pieceCount / count).toInt(), pieces.pieceCount - 1)
        if (piece != now) {
          haptics.step()
          touch(piece)
        }
      }
    },
  ) {
    val gap = 2.dp.toPx()
    // The one under the finger comes last, because it's larger than its place.
    var raised: Pair<Offset, Tile>? = null
    for (index in 0 until count) {
      val shown = pieces.tile(index, count, has)
      val place = Offset(index % columns * side, index / columns * side)
      if (touched != null && touched in pieces.piecesOf(index, count)) raised = place to shown
      else drawTile(shown, place, Size(side - gap, side - gap), CornerRadius(3.dp.toPx()), color, rest)
    }
    raised?.let { (place, shown) ->
      val more = 4.dp.toPx()
      val size = Size(side - gap + more * 2, side - gap + more * 2)
      drawRoundRect(back, place - Offset(more, more), size, CornerRadius(5.dp.toPx()))
      drawTile(shown, place - Offset(more, more), size, CornerRadius(5.dp.toPx()), color, rest)
      drawRoundRect(ink, place - Offset(more, more), size, CornerRadius(5.dp.toPx()), Stroke(2.dp.toPx()))
    }
  }
}

@Composable
internal fun ActivityPart(details: Details) = PartList(16.dp) {
  item { SpeedCard(details) }
  if (details.events.isNotEmpty()) item { InfoCard(stringResource(R.string.events)) { details.events.forEach { event -> row { EventLine(event) } } } }
}

@Composable
private fun SpeedCard(details: Details) {
  val status = LocalStatusColors.current
  val haptics = LocalHaptics.current
  var chosen by remember { mutableStateOf<SpeedSample?>(null) }
  Column(Modifier.readable().paper().padding(16.dp), Arrangement.spacedBy(12.dp)) {
    val down = chosen?.download ?: details.snapshot.downloadRate
    val up = chosen?.upload ?: details.snapshot.uploadRate
    Row(horizontalArrangement = Arrangement.spacedBy(8.dp), verticalAlignment = Alignment.CenterVertically) {
      Speed(R.drawable.ic_arrow_down, down, status.download, stringResource(R.string.download_speed))
      Speed(R.drawable.ic_arrow_up, up, status.upload, stringResource(R.string.upload_speed))
      chosen?.let {
        Text(
          Format.time(it.date), Modifier.weight(1f), MaterialTheme.colorScheme.onSurfaceVariant, textAlign = TextAlign.End, maxLines = 1,
          style = MaterialTheme.typography.bodyMedium.copy(fontFeatureSettings = "tnum"))
      }
    }
    SpeedLines(details.speedHistory, 4, stringResource(R.string.speed_chart), Modifier.height(190.dp), chosen) {
      if (it != null && it.date != chosen?.date) haptics.step()
      chosen = it
    }
  }
}

@Composable
private fun EventLine(event: Event) {
  val status = LocalStatusColors.current
  Row(Modifier.fillMaxWidth().semantics(mergeDescendants = true) {}.padding(horizontal = 16.dp, vertical = 12.dp), Arrangement.spacedBy(12.dp)) {
    Box(Modifier.size(18.dp, 20.dp), Alignment.Center) {
      when (event.kind) {
        Event.Kind.info -> Box(Modifier.size(6.dp).background(MaterialTheme.colorScheme.onSurfaceVariant, CircleShape))
        Event.Kind.warning -> Icon(painterResource(R.drawable.ic_line_warning), null, Modifier.size(18.dp), status.warning)
        Event.Kind.error -> Icon(painterResource(R.drawable.ic_warning), null, Modifier.size(18.dp), status.error)
      }
    }
    Column(Modifier.weight(1f), Arrangement.spacedBy(2.dp)) {
      Text(event.message, style = MaterialTheme.typography.bodyMedium)
      Text(Format.time(event.date), color = MaterialTheme.colorScheme.outline, style = captionStyle)
    }
  }
}
