package app.bitrig.swirl.ui.transfers

import androidx.annotation.DrawableRes
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ColumnScope
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.draw.clip
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.lifecycle.viewModelScope
import app.bitrig.swirl.R
import app.bitrig.swirl.engine.TransferPriority
import app.bitrig.swirl.engine.remote.RemoteRight
import app.bitrig.swirl.feel.LocalHaptics
import app.bitrig.swirl.player.PlayRequest
import app.bitrig.swirl.player.PlayerActivity
import app.bitrig.swirl.ui.AppModel
import app.bitrig.swirl.ui.SheetContent
import app.bitrig.swirl.ui.add.MenuItem
import app.bitrig.swirl.ui.add.MenuLine
import app.bitrig.swirl.ui.categories.CategoryChoices
import app.bitrig.swirl.ui.categories.moveFiles
import app.bitrig.swirl.ui.parts.DropdownMenu
import app.bitrig.swirl.ui.parts.DropdownMenuItem
import app.bitrig.swirl.ui.parts.TextDialog
import app.bitrig.swirl.ui.parts.icon
import app.bitrig.swirl.ui.parts.isPlayable
import app.bitrig.swirl.ui.parts.title
import app.bitrig.swirl.ui.remote.SendToServers
import app.bitrig.swirl.ui.remote.shownRight
import app.bitrig.swirl.ui.shell.rememberFolderPicker
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch

/** One of the two or three large buttons a menu begins with. */
internal class MenuButton(@param:DrawableRes val icon: Int, val title: String, val isEnabled: Boolean = true, val act: () -> Unit)

/** What's done most, side by side at the top of a menu. */
@Composable
internal fun MenuButtons(vararg buttons: MenuButton) {
  Row(Modifier.fillMaxWidth().padding(horizontal = 12.dp), Arrangement.spacedBy(4.dp)) {
    buttons.forEach { button ->
      Column(
        Modifier.weight(1f).clip(RoundedCornerShape(16.dp)).clickable(button.isEnabled, role = Role.Button, onClick = button.act).heightIn(min = 60.dp).padding(horizontal = 4.dp, vertical = 8.dp)
          .alpha(if (button.isEnabled) 1f else 0.4f),
        Arrangement.spacedBy(4.dp, Alignment.CenterVertically), Alignment.CenterHorizontally,
      ) {
        Icon(painterResource(button.icon), null, Modifier.size(24.dp))
        Text(button.title, textAlign = TextAlign.Center, style = MaterialTheme.typography.bodySmall)
      }
    }
  }
}

/** Leads to more of the menu. */
@Composable
internal fun MenuFolder(@DrawableRes icon: Int, title: String, detail: String? = null, open: () -> Unit) = DropdownMenuItem(
  {
    Column(Modifier.fillMaxWidth()) {
      Text(title)
      if (detail != null) Text(detail, color = MaterialTheme.colorScheme.onSurfaceVariant, style = MaterialTheme.typography.bodySmall)
    }
  }, open, leadingIcon = { Icon(painterResource(icon), null) },
  trailingIcon = { Icon(painterResource(R.drawable.ic_chevron_right), null, tint = MaterialTheme.colorScheme.outline) })

/** Goes back from there. */
@Composable
internal fun MenuBack(title: String, back: () -> Unit) {
  DropdownMenuItem({ Text(title, style = MaterialTheme.typography.titleMedium) }, back, leadingIcon = { Icon(painterResource(R.drawable.ic_chevron_left), stringResource(R.string.back)) })
  MenuLine()
}

private enum class MenuPart { All, Priority, Labels, Category, Queue }

/**
 * Everything that can be done with one or more transfers, in the order of the iPhone's TransferMenu.swift. It opens at whatever it's next to.
 * @param isOnPage Leaves out what a transfer's page already has as buttons.
 */
@Composable
fun TransferMenu(app: AppModel, ids: Set<String>, isOpen: Boolean, isOnPage: Boolean = false, close: () -> Unit) {
  val state by app.transfers.state.collectAsStateWithLifecycle()
  val chosen = state.torrents.filter { it.id in ids }
  val one = chosen.singleOrNull()
  val isInCloud = app.isInCloud(ids)
  val store = app.transfers
  val context = LocalContext.current
  val haptics = LocalHaptics.current
  var part by remember { mutableStateOf(MenuPart.All) }
  // Not while it's still fading out.
  LaunchedEffect(isOpen) {
    if (isOpen) return@LaunchedEffect
    delay(300)
    part = MenuPart.All
  }
  var isRenaming by remember { mutableStateOf(false) }
  var isNaming by remember { mutableStateOf(false) }
  val pickFolder = rememberFolderPicker(app, server = true) { path -> if (path != null) app.moveFiles(ids, path) }
  // A device that may only look at the server that's shown, or add to it, gets nothing there that it would refuse.
  val may = shownRight(app)
  val controls = may >= RemoteRight.control

  @Composable
  fun Act(icon: Int, title: String, isDangerous: Boolean = false, run: () -> Unit) = MenuItem(icon, title, isDangerous = isDangerous) {
    close()
    run()
  }

  /** The largest video or song in it. */
  fun play(id: String) = app.viewModelScope.launch {
    val file = runCatching { store.details(id).files }.getOrDefault(emptyList()).filter { isPlayable(it.name) && it.priority != 0 }.maxByOrNull { it.length } ?: return@launch
    PlayerActivity.open(context, PlayRequest.torrent(id, file.index, file.name))
  }

  @Composable
  fun ColumnScope.Everything() {
    if (controls) {
      if (isOnPage) {
        Act(R.drawable.ic_force_start, stringResource(R.string.force_start)) { store.forceStart(ids) }
        Act(R.drawable.ic_stop, stringResource(R.string.stop)) { store.stop(ids) }
      } else {
        MenuButtons(
          if (chosen.any { it.activity.isResting }) MenuButton(R.drawable.ic_play, stringResource(R.string.resume)) { close(); store.resume(ids) }
          else MenuButton(R.drawable.ic_pause, stringResource(R.string.pause)) { close(); store.pause(ids) },
          MenuButton(R.drawable.ic_force_start, stringResource(R.string.force_start)) { close(); store.forceStart(ids) },
          MenuButton(R.drawable.ic_stop, stringResource(R.string.stop)) { close(); store.stop(ids) })
      }
      MenuLine()
      MenuItem(R.drawable.ic_queue, stringResource(R.string.sequential), chosen.isNotEmpty() && chosen.all { it.isSequential }) {
        haptics.switched(chosen.any { !it.isSequential })
        store.setSequential(ids, chosen.any { !it.isSequential })
        close()
      }
      SuperSeedingItem(app, chosen, ids, close)
      MenuFolder(R.drawable.ic_double_up, stringResource(R.string.priority)) { part = MenuPart.Priority }
      MenuFolder(R.drawable.ic_line_tag, stringResource(R.string.labels)) { part = MenuPart.Labels }
      MenuFolder(R.drawable.ic_line_folder, stringResource(R.string.watch_category)) { part = MenuPart.Category }
      // Category, labels, priority, limits, goals and folder together, with a preview, progress and Undo: EditTransfers.kt.
      Act(R.drawable.ic_edit, stringResource(R.string.edit_transfers_dots)) { app.sheet = SheetContent.EditTransfers(ids) }
      MenuFolder(R.drawable.ic_queue, stringResource(R.string.queue)) { part = MenuPart.Queue }
      MenuLine()
      if (one != null) {
        // Also while it's on its way to the cloud, and from there once it arrived.
        if (one.hasMetadata) Act(R.drawable.ic_play, stringResource(R.string.play)) { play(one.id) }
        Act(R.drawable.ic_rename, stringResource(R.string.rename_dots)) { isRenaming = true }
      }
      if (!isInCloud) Act(R.drawable.ic_line_check_circle, stringResource(R.string.verify_data)) { store.recheck(ids) }
      else Act(R.drawable.ic_cloud, stringResource(R.string.check_cloud_files)) { store.recheck(ids) }
      if (chosen.any { it.check?.isPaused == false }) Act(R.drawable.ic_pause, stringResource(R.string.pause_check)) { store.pauseCheck(ids) }
      if (chosen.any { it.check?.isPaused == true }) Act(R.drawable.ic_play, stringResource(R.string.resume_check)) { store.resumeCheck(ids) }
      Act(R.drawable.ic_tracker, stringResource(R.string.ask_trackers)) { store.reannounce(ids) }
    }
    SendToServers(app, ids, close)
    if (!isInCloud && controls) Act(R.drawable.ic_move, stringResource(R.string.move_files), run = pickFolder)
    if (controls) MenuLine()
    Act(R.drawable.ic_link, stringResource(R.string.copy_magnet)) { app.copyMagnets(ids) }
    Act(R.drawable.ic_line_share, stringResource(R.string.share)) { share(app, ids) }
    if (one != null) Act(if (isInCloud) R.drawable.ic_cloud else R.drawable.ic_line_folder, stringResource(if (isInCloud) R.string.show_in_cloud else R.string.show_in_files)) { app.reveal(one.id) }
    if (controls) {
      MenuLine()
      Act(R.drawable.ic_line_trash, stringResource(R.string.remove_dots), true) { app.requestRemoval(ids) }
      // Its data only goes along for a device that manages.
      if (may >= RemoteRight.manage) Act(R.drawable.ic_delete, stringResource(R.string.remove_and_delete_dots), true) { app.requestRemoval(ids, true) }
    }
  }

  DropdownMenu(isOpen && chosen.isNotEmpty(), close) {
    when (part) {
      MenuPart.All -> Everything()
      MenuPart.Priority -> {
        MenuBack(stringResource(R.string.priority)) { part = MenuPart.All }
        val now = chosen.map { it.priority }.distinct().singleOrNull()?.let(TransferPriority::of)
        TransferPriority.entries.forEach { priority ->
          MenuItem(priority.icon, stringResource(priority.title), priority == now) {
            if (priority != now) haptics.select()
            store.setPriority(ids, priority)
            close()
          }
        }
      }
      MenuPart.Labels -> {
        MenuBack(stringResource(R.string.labels)) { part = MenuPart.All }
        LabelChoices(app, ids) {
          close()
          isNaming = true
        }
      }
      MenuPart.Category -> {
        MenuBack(stringResource(R.string.watch_category)) { part = MenuPart.All }
        CategoryChoices(app, ids, close)
      }
      MenuPart.Queue -> {
        MenuBack(stringResource(R.string.queue)) { part = MenuPart.All }
        Act(R.drawable.ic_double_up, stringResource(R.string.move_to_top)) { store.moveInQueue(ids, 0) }
        Act(R.drawable.ic_double_down, stringResource(R.string.move_to_bottom)) { store.moveInQueue(ids, Int.MAX_VALUE) }
      }
    }
  }
  if (isRenaming && one != null) TextDialog(stringResource(R.string.rename), one.name, stringResource(R.string.name), stringResource(R.string.rename), { isRenaming = false }) {
    isRenaming = false
    store.rename(one.id, it)
  }
  if (isNaming) NewLabelDialog(app, ids) { isNaming = false }
}

/** Every label, to put on these transfers or take off them. */
@Composable
internal fun LabelChoices(app: AppModel, ids: Set<String>, name: () -> Unit) {
  val state by app.transfers.state.collectAsStateWithLifecycle()
  val haptics = LocalHaptics.current
  val chosen = state.torrents.filter { it.id in ids }
  state.labels.forEach { label ->
    val isOn = chosen.isNotEmpty() && chosen.all { label.name in it.labels }
    DropdownMenuItem(
      { Text(label.name, Modifier.fillMaxWidth(), maxLines = 1, overflow = TextOverflow.Ellipsis) },
      {
        haptics.select()
        app.transfers.setLabels(ids, if (isOn) null else label.name, if (isOn) label.name else null)
      }, leadingIcon = { Icon(painterResource(R.drawable.ic_line_tag), null) },
      trailingIcon = { if (isOn) Icon(painterResource(R.drawable.ic_check), stringResource(R.string.on), tint = MaterialTheme.colorScheme.primary) })
  }
  if (state.labels.isNotEmpty()) MenuLine()
  MenuItem(R.drawable.ic_add, stringResource(R.string.new_label_dots), act = name)
}

@Composable
internal fun NewLabelDialog(app: AppModel, ids: Set<String>, close: () -> Unit) {
  val haptics = LocalHaptics.current
  TextDialog(stringResource(R.string.new_label), "", stringResource(R.string.label_name), stringResource(R.string.add), close, hint = "Linux ISOs") {
    close()
    haptics.success()
    app.transfers.setLabels(ids, adding = it)
  }
}

/** Shares the files of what's finished, and the link of what isn't. */
internal fun share(app: AppModel, ids: Set<String>) {
  val one = ids.singleOrNull()?.let(app.transfers::find)
  if (one != null && one.isComplete && one.destination == null) app.share(one.id) else app.shareMagnets(ids)
}
