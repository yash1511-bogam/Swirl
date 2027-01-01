package app.bitrig.swirl.ui.detail

import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.lazy.itemsIndexed
import app.bitrig.swirl.ui.parts.DropdownMenu
import app.bitrig.swirl.ui.parts.DropdownMenuItem
import app.bitrig.swirl.ui.parts.FilledTonalButton
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import app.bitrig.swirl.ui.parts.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import app.bitrig.swirl.ui.parts.TriStateCheckbox
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.rotate
import androidx.compose.ui.layout.layout
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.res.pluralStringResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.state.ToggleableState
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import app.bitrig.swirl.R
import app.bitrig.swirl.engine.FilePriority
import app.bitrig.swirl.engine.Torrent
import app.bitrig.swirl.engine.TorrentFile
import app.bitrig.swirl.feel.LocalHaptics
import app.bitrig.swirl.feel.Springs
import app.bitrig.swirl.player.PlayRequest
import app.bitrig.swirl.player.PlayerActivity
import app.bitrig.swirl.system.Folders
import app.bitrig.swirl.system.Format
import app.bitrig.swirl.ui.AppModel
import app.bitrig.swirl.ui.cloud.checkTitle
import app.bitrig.swirl.ui.parts.Centered
import app.bitrig.swirl.ui.parts.Empty
import app.bitrig.swirl.ui.parts.LocalMayChange
import app.bitrig.swirl.ui.parts.Ring
import app.bitrig.swirl.ui.parts.TextDialog
import app.bitrig.swirl.ui.parts.card
import app.bitrig.swirl.ui.parts.fileIcon
import app.bitrig.swirl.ui.parts.groupShape
import app.bitrig.swirl.ui.parts.isPlayable
import app.bitrig.swirl.ui.parts.readable
import app.bitrig.swirl.ui.parts.title
import app.bitrig.swirl.ui.theme.LocalStatusColors
import java.io.File

@Composable
fun FilesSection(app: AppModel, torrent: Torrent, files: List<TorrentFile>) {
  val context = LocalContext.current
  var open by rememberSaveable { mutableStateOf(emptySet<String>()) }
  var renaming by remember { mutableStateOf<TorrentFile?>(null) }
  // What was changed shows at once, until the engine says the same.
  var changed by remember(files) { mutableStateOf(emptyMap<Int, Int>()) }
  val shown = files.map { file -> changed[file.index]?.let { file.copy(priority = it) } ?: file }
  val priorities = shown.associate { it.index to it.priority }
  val rows = FileNode.tree(shown).rows(open)
  // A server's files only change, and play, for a device that may control the transfer there.
  val canControl = LocalMayChange.current

  fun set(indices: List<Int>, priority: FilePriority) {
    changed = changed + indices.associateWith { priority.raw }
    app.transfers.setFilePriorities(torrent.id, indices, priority)
  }

  SectionList {
    if (files.isEmpty()) {
      item {
        Centered { Empty(
          stringResource(if (torrent.hasMetadata) R.string.no_files else R.string.waiting_metadata), if (torrent.hasMetadata) "" else stringResource(R.string.waiting_metadata_detail),
          icon = R.drawable.ic_folder) }
      }
      return@SectionList
    }
    item {
      FlowRow(Modifier.readable(), Arrangement.spacedBy(8.dp), itemVerticalAlignment = Alignment.CenterVertically) {
        FilledTonalButton({ set(files.map { it.index }, FilePriority.normal) }, enabled = canControl) { Text(stringResource(R.string.download_all)) }
        FilledTonalButton({ set(files.map { it.index }, FilePriority.skip) }, enabled = canControl) { Text(stringResource(R.string.skip_all)) }
        Text(
          pluralStringResource(R.plurals.files_of, files.size, priorities.values.count { it != 0 }, files.size), Modifier.padding(horizontal = 8.dp),
          MaterialTheme.colorScheme.onSurfaceVariant, style = MaterialTheme.typography.bodyMedium)
      }
    }
    itemsIndexed(rows, { _, row -> row.first.id }) { index, (node, depth) ->
      // The list spaces its groups apart, but these rows are one.
      Box(Modifier.readable().animateItem().offsetUp(index).clip(groupShape(index, rows.size)).background(card)) {
        FileRow(
          node, depth, priorities, node.id in open, torrent, { set(node.indices, it) },
          open = {
            val file = node.file
            if (node.isFolder) open = if (node.id in open) open - node.id else open + node.id
            else if (file != null) openFile(app, torrent, file, context, canPlay = canControl)
          },
          // Also while it's on its way to the cloud, and from there once it arrived.
          play = node.file?.takeIf { isPlayable(it.name) && canControl }?.let { file -> { PlayerActivity.open(context, PlayRequest.torrent(torrent.id, file.index, file.name)) } },
          finished = node.file?.takeIf { it.progress >= 1 && torrent.destination == null }?.let { file -> { use -> app.findFile(torrent.id, file.path, use) } },
          rename = node.file?.takeIf { canControl }?.let { file -> { renaming = file } }, reveal = { app.reveal(torrent.id) })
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

/** Takes back most of the space between groups, so that the rows of one group are close together. */
private fun Modifier.offsetUp(index: Int) = if (index == 0) this else layout { measurable, constraints ->
  val placeable = measurable.measure(constraints)
  val less = 14.dp.roundToPx()
  layout(placeable.width, (placeable.height - less).coerceAtLeast(0)) { placeable.place(0, -less) }
}

/** Opens a file: in the cloud browser, in the player, or with another app once it's there. Without `canPlay`, it isn't played. */
internal fun openFile(app: AppModel, torrent: Torrent, file: TorrentFile, context: android.content.Context, canPlay: Boolean = true) {
  if (torrent.destination != null) return app.reveal(torrent.id)
  if (canPlay && isPlayable(file.name)) return PlayerActivity.open(context, PlayRequest.torrent(torrent.id, file.index, file.name))
  if (file.progress >= 1) app.findFile(torrent.id, file.path) { if (!Folders.open(context, it)) Folders.openWith(context, it) }
}

@Composable
private fun FileRow(
  node: FileNode, depth: Int, priorities: Map<Int, Int>, isOpen: Boolean, torrent: Torrent, set: (FilePriority) -> Unit, open: () -> Unit, play: (() -> Unit)?,
  finished: (((File) -> Unit) -> Unit)?, rename: (() -> Unit)?, reveal: () -> Unit,
) {
  val haptics = LocalHaptics.current
  val context = LocalContext.current
  val states = node.indices.mapNotNull { priorities[it] }.toSet()
  val isWanted = states.any { it != 0 }
  var hasMenu by remember { mutableStateOf(false) }
  val mayChange = LocalMayChange.current
  val turn by animateFloatAsState(if (isOpen) 90f else 0f, Springs.light(), label = "open")
  Row(
    Modifier.fillMaxWidth().clickable(role = Role.Button, onClick = open).heightIn(min = 60.dp).padding(start = 4.dp + 16.dp * depth, top = 4.dp, bottom = 4.dp),
    verticalAlignment = Alignment.CenterVertically,
  ) {
    TriStateCheckbox(
      if (!isWanted) ToggleableState.Off else if (0 in states) ToggleableState.Indeterminate else ToggleableState.On,
      {
        haptics.switched(!isWanted)
        set(if (isWanted) FilePriority.skip else FilePriority.normal)
      }, Modifier.semantics { contentDescription = node.name })
    Icon(
      painterResource(if (node.isFolder) (if (isOpen) R.drawable.ic_folder_open else R.drawable.ic_folder) else fileIcon(node.name)), null, Modifier.size(24.dp),
      if (node.isFolder) MaterialTheme.colorScheme.primary else MaterialTheme.colorScheme.onSurfaceVariant)
    Column(Modifier.weight(1f).padding(start = 12.dp)) {
      Text(
        node.name, color = if (isWanted) MaterialTheme.colorScheme.onSurface else MaterialTheme.colorScheme.onSurfaceVariant, style = MaterialTheme.typography.bodyLarge,
        maxLines = 2, overflow = TextOverflow.MiddleEllipsis)
      val parts = listOfNotNull(
        Format.bytes(node.length), Format.percent(node.progress).takeIf { isWanted },
        states.singleOrNull()?.let(FilePriority::of)?.takeIf { it != FilePriority.normal }?.let { stringResource(it.title) },
        checkTitle(node.file?.check)?.let { stringResource(it) })
      Text(parts.joinToString(" · "), color = MaterialTheme.colorScheme.onSurfaceVariant, style = MaterialTheme.typography.bodySmall)
    }
    if (isWanted && node.progress < 1) Ring(node.progress, LocalStatusColors.current.download, 24.dp)
    else if (isWanted) Icon(painterResource(R.drawable.ic_check_circle), stringResource(R.string.complete), Modifier.size(22.dp), LocalStatusColors.current.upload)
    if (node.isFolder) Icon(painterResource(R.drawable.ic_chevron_right), stringResource(if (isOpen) R.string.expanded else R.string.collapsed), Modifier.padding(start = 8.dp).rotate(turn), MaterialTheme.colorScheme.outline)
    Box {
      IconButton({ hasMenu = true }) { Icon(painterResource(R.drawable.ic_more), stringResource(R.string.more), tint = MaterialTheme.colorScheme.onSurfaceVariant) }
      DropdownMenu(hasMenu, { hasMenu = false }, shape = MaterialTheme.shapes.large) {
        @Composable
        fun item(icon: Int, title: String, isChosen: Boolean = false, act: () -> Unit) = DropdownMenuItem(
          { Text(title) }, {
            hasMenu = false
            act()
          }, leadingIcon = { Icon(painterResource(icon), null) },
          trailingIcon = { if (isChosen) Icon(painterResource(R.drawable.ic_check), stringResource(R.string.on), tint = MaterialTheme.colorScheme.primary) })
        if (play != null) item(R.drawable.ic_play, stringResource(R.string.play), act = play)
        if (mayChange) {
          FilePriority.entries.forEach { priority ->
            item(if (priority == FilePriority.skip) R.drawable.ic_close else priorityIcon(priority), stringResource(priority.title), states.singleOrNull() == priority.raw) {
              haptics.select()
              set(priority)
            }
          }
          HorizontalDivider()
        }
        if (finished != null) {
          item(R.drawable.ic_open_in_new, stringResource(R.string.open_with)) { finished { Folders.openWith(context, it) } }
          item(R.drawable.ic_share, stringResource(R.string.share)) { finished { Folders.share(context, listOf(it)) } }
        }
        if (rename != null) item(R.drawable.ic_rename, stringResource(R.string.rename_dots)) { rename() }
        item(if (torrent.destination == null) R.drawable.ic_folder else R.drawable.ic_cloud, stringResource(if (torrent.destination == null) R.string.show_in_files else R.string.show_in_cloud)) { reveal() }
      }
    }
  }
}

internal fun priorityIcon(priority: FilePriority) = when (priority) {
  FilePriority.highest -> R.drawable.ic_double_up
  FilePriority.high -> R.drawable.ic_up
  FilePriority.normal -> R.drawable.ic_remove
  else -> R.drawable.ic_down
}
