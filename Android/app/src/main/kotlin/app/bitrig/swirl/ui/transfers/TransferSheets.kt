package app.bitrig.swirl.ui.transfers

import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.text.TextAutoSize
import app.bitrig.swirl.ui.parts.Button
import androidx.compose.material3.ButtonGroupDefaults
import app.bitrig.swirl.ui.parts.FilledTonalButton
import app.bitrig.swirl.ui.parts.FilterChip
import androidx.compose.material3.Icon
import app.bitrig.swirl.ui.parts.IconButton
import androidx.compose.material3.MaterialTheme
import app.bitrig.swirl.ui.parts.OutlinedTextField
import androidx.compose.material3.Text
import androidx.compose.material3.ToggleButton
import androidx.compose.material3.ToggleButtonDefaults
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalResources
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.role
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.input.KeyboardCapitalization
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import app.bitrig.swirl.R
import app.bitrig.swirl.engine.TransferPriority
import app.bitrig.swirl.engine.remote.RemoteRight
import app.bitrig.swirl.feel.Haptic
import app.bitrig.swirl.feel.LocalHaptics
import app.bitrig.swirl.store.EngineSettings
import app.bitrig.swirl.store.SortKey
import app.bitrig.swirl.system.Format
import app.bitrig.swirl.ui.AppModel
import app.bitrig.swirl.ui.Filter
import app.bitrig.swirl.ui.categories.categoriesOf
import app.bitrig.swirl.ui.categories.moveFiles
import app.bitrig.swirl.ui.SheetContent
import app.bitrig.swirl.ui.parts.Group
import app.bitrig.swirl.ui.parts.GroupScope
import app.bitrig.swirl.ui.parts.InfoRow
import app.bitrig.swirl.ui.parts.FillingArrow
import app.bitrig.swirl.ui.parts.LocalMayChange
import app.bitrig.swirl.ui.parts.Ring
import app.bitrig.swirl.ui.parts.Row
import app.bitrig.swirl.ui.parts.SegmentedControl
import app.bitrig.swirl.ui.parts.Sheet
import app.bitrig.swirl.ui.parts.SwitchRow
import app.bitrig.swirl.ui.parts.TextDialog
import app.bitrig.swirl.ui.parts.card
import app.bitrig.swirl.ui.parts.icon
import app.bitrig.swirl.ui.parts.status
import app.bitrig.swirl.ui.parts.title
import app.bitrig.swirl.ui.remote.sendToServer
import app.bitrig.swirl.ui.remote.shownRight
import app.bitrig.swirl.ui.shell.StorageRow
import app.bitrig.swirl.ui.shell.rememberFolderPicker
import app.bitrig.swirl.ui.theme.LocalStatusColors
import app.bitrig.swirl.ui.theme.isMaterial
import app.bitrig.swirl.ui.title

/** One thing to do, in a menu that's a group of rows. */
private fun GroupScope.act(icon: Int, title: String, isDangerous: Boolean = false, isChecked: Boolean = false, run: () -> Unit) = row {
  val color = if (isDangerous) MaterialTheme.colorScheme.error else MaterialTheme.colorScheme.onSurface
  Row(
    title, Modifier.clickable(role = Role.Button, onClick = run), icon = icon,
    iconColor = if (isDangerous) color else MaterialTheme.colorScheme.primary,
  ) { if (isChecked) Icon(painterResource(R.drawable.ic_check), stringResource(R.string.on), tint = MaterialTheme.colorScheme.primary) }
}

/** Everything that can be done with one or more transfers: the Mac app's context menu, for thumbs. */
@Composable
fun ActionsSheet(app: AppModel, ids: Set<String>, close: () -> Unit) {
  val state by app.transfers.state.collectAsStateWithLifecycle()
  val chosen = state.torrents.filter { it.id in ids }
  if (chosen.isEmpty()) return close()
  val one = chosen.singleOrNull()
  val isInCloud = app.isInCloud(ids)
  val store = app.transfers
  val pickFolder = rememberFolderPicker(app, server = true) { path ->
    if (path != null) app.moveFiles(ids, path)
    close()
  }
  val servers by app.swirl.remote.servers.collectAsStateWithLifecycle()
  val shownServer by app.swirl.remote.chosen.collectAsStateWithLifecycle()
  val resources = LocalResources.current
  // A device that may only look at the server that's shown, or add to it, gets nothing there that it would refuse.
  val may = shownRight(app)
  val controls = may >= RemoteRight.control
  var renaming by remember { mutableStateOf<String?>(null) }

  fun run(work: () -> Unit) {
    work()
    close()
  }

  Sheet(null, close) {
    Row(Modifier.padding(horizontal = 8.dp), Arrangement.spacedBy(12.dp), Alignment.CenterVertically) {
      val size = chosen.sumOf { it.wantedSize }
      val done = chosen.sumOf { it.completedSize }
      Ring(if (one != null) one.shownProgress else if (size > 0) done.toDouble() / size else 0.0, MaterialTheme.colorScheme.primary, 52.dp) {
        Text(Format.percent(if (one != null) one.shownProgress else if (size > 0) done.toDouble() / size else 0.0), style = MaterialTheme.typography.labelSmall)
      }
      Column {
        Text(one?.name ?: androidx.compose.ui.res.pluralStringResource(R.plurals.transfer_count, ids.size, ids.size), style = MaterialTheme.typography.titleMedium, maxLines = 2, overflow = TextOverflow.Ellipsis)
        Text(one?.status(LocalResources.current) ?: stringResource(R.string.of_amount, Format.bytes(done), Format.bytes(size)), color = MaterialTheme.colorScheme.onSurfaceVariant, style = MaterialTheme.typography.bodyMedium)
      }
    }
    if (controls) PriorityPicker(chosen.map { it.priority }.distinct().singleOrNull()?.let(TransferPriority::of)) { store.setPriority(ids, it) }
    if (controls) Group {
      if (chosen.any { it.activity.isResting }) act(R.drawable.ic_play, app.getString(R.string.resume)) { run { store.resume(ids) } }
      if (chosen.any { !it.activity.isResting }) act(R.drawable.ic_pause, app.getString(R.string.pause)) { run { store.pause(ids) } }
      act(R.drawable.ic_force_start, app.getString(R.string.force_start)) { run { store.forceStart(ids) } }
      act(R.drawable.ic_stop, app.getString(R.string.stop)) { run { store.stop(ids) } }
    }
    if (controls) Group {
      row { SwitchRow(stringResource(R.string.sequential), chosen.all { it.isSequential }, icon = R.drawable.ic_queue) { store.setSequential(ids, it) } }
      // Complete and kept here, as on the other devices.
      if (chosen.none { !it.isComplete || it.destination != null }) row { SwitchRow(stringResource(R.string.super_seeding), chosen.all { it.superSeeds }, icon = R.drawable.ic_arrow_circle_up) { store.setSuperSeeding(ids, it) } }
      act(R.drawable.ic_label, app.getString(R.string.labels)) { app.sheet = SheetContent.Labels(ids) }
      act(R.drawable.ic_folder, app.getString(R.string.move_to_category)) { app.sheet = SheetContent.Category(ids) }
      act(R.drawable.ic_edit, app.getString(R.string.edit_transfers_dots)) { app.sheet = SheetContent.EditTransfers(ids) }
      act(R.drawable.ic_double_up, app.getString(R.string.move_to_top)) { run { store.moveInQueue(ids, 0) } }
      act(R.drawable.ic_double_down, app.getString(R.string.move_to_bottom)) { run { store.moveInQueue(ids, Int.MAX_VALUE) } }
      if (one != null) act(R.drawable.ic_rename, app.getString(R.string.rename_dots)) { renaming = one.name }
    }
    if (controls) Group {
      if (!isInCloud) act(R.drawable.ic_verify, app.getString(R.string.verify_data)) { run { store.recheck(ids) } }
      else act(R.drawable.ic_cloud, app.getString(R.string.check_cloud_files)) { run { store.recheck(ids) } }
      if (chosen.any { it.check?.isPaused == false }) act(R.drawable.ic_pause, app.getString(R.string.pause_check)) { run { store.pauseCheck(ids) } }
      if (chosen.any { it.check?.isPaused == true }) act(R.drawable.ic_play, app.getString(R.string.resume_check)) { run { store.resumeCheck(ids) } }
      act(R.drawable.ic_tracker, app.getString(R.string.ask_trackers)) { run { store.reannounce(ids) } }
      // Only while this device is shown, to the servers that may add.
      if (shownServer == null) servers.filter { it.rights >= RemoteRight.add }.forEach { server ->
        act(R.drawable.ic_connection, resources.getString(R.string.remote_send_to, server.name)) {
          run { app.sendToServer(server.id, server.name, ids) }
        }
      }
      if (!isInCloud) act(R.drawable.ic_move, app.getString(R.string.move_files)) { pickFolder() }
    }
    Group {
      if (app.isSelecting) act(R.drawable.ic_done_all, app.getString(R.string.select_all)) { run { app.selection = app.shown(state.torrents, app.swirl.prefs.values.sort, false).map { it.id }.toSet() } }
      act(R.drawable.ic_link, app.getString(R.string.copy_magnet)) { run { app.copyMagnets(ids) } }
      act(R.drawable.ic_share, app.getString(R.string.share_magnet)) { run { app.shareMagnets(ids) } }
      if (one != null) {
        if (one.isComplete && !isInCloud) act(R.drawable.ic_file, app.getString(R.string.share_files)) { run { app.share(one.id) } }
        act(if (isInCloud) R.drawable.ic_cloud else R.drawable.ic_folder, app.getString(if (isInCloud) R.string.show_in_cloud else R.string.show_in_files)) { run { app.reveal(one.id) } }
      }
    }
    if (controls) Group {
      act(R.drawable.ic_delete, app.getString(R.string.remove_dots), true) { run { app.requestRemoval(ids) } }
      // Its data only goes along for a device that manages.
      if (may >= RemoteRight.manage) act(R.drawable.ic_delete, app.getString(R.string.remove_and_delete_dots), true) { run { app.requestRemoval(ids, true) } }
    }
  }
  renaming?.let { name ->
    TextDialog(stringResource(R.string.rename), name, stringResource(R.string.name), stringResource(R.string.rename), { renaming = null }) {
      renaming = null
      run { store.rename(ids.first(), it) }
    }
  }
}

/** Four buttons that belong together; the chosen one changes its shape. In Swirl's own look they're one piece with a lens in it. */
@Composable
fun PriorityPicker(chosen: TransferPriority?, modifier: Modifier = Modifier, choose: (TransferPriority) -> Unit) {
  val haptics = LocalHaptics.current
  val all = TransferPriority.entries.reversed()
  if (!isMaterial) return SegmentedControl(all, chosen, { stringResource((it ?: TransferPriority.normal).title) }, modifier) {
    if (it != chosen) haptics.select()
    if (it != null) choose(it)
  }
  val mayChange = LocalMayChange.current
  Row(modifier.fillMaxWidth(), Arrangement.spacedBy(ButtonGroupDefaults.ConnectedSpaceBetween)) {
    all.forEachIndexed { index, priority ->
      ToggleButton(
        priority == chosen,
        {
          if (priority != chosen) haptics.select()
          choose(priority)
        }, Modifier.weight(1f).semantics { role = Role.RadioButton }, enabled = mayChange,
        shapes = when (index) {
          0 -> ButtonGroupDefaults.connectedLeadingButtonShapes()
          all.lastIndex -> ButtonGroupDefaults.connectedTrailingButtonShapes()
          else -> ButtonGroupDefaults.connectedMiddleButtonShapes()
        },
        colors = ToggleButtonDefaults.colors(containerColor = card), contentPadding = PaddingValues(horizontal = 8.dp, vertical = 8.dp),
      ) {
        Column(horizontalAlignment = Alignment.CenterHorizontally) {
          Icon(painterResource(priority.icon), null, Modifier.size(20.dp))
          Text(
            stringResource(priority.title), style = MaterialTheme.typography.labelMedium, maxLines = 1, autoSize = TextAutoSize.StepBased(7.sp, MaterialTheme.typography.labelMedium.fontSize, 0.5.sp))
        }
      }
    }
  }
}

/** Puts labels on transfers, or takes them off. */
@Composable
fun LabelsSheet(app: AppModel, ids: Set<String>, close: () -> Unit) {
  val state by app.transfers.state.collectAsStateWithLifecycle()
  val haptics = LocalHaptics.current
  val chosen = state.torrents.filter { it.id in ids }
  var name by remember { mutableStateOf("") }
  fun add() {
    val new = name.trim().ifEmpty { return }
    haptics.success()
    app.transfers.setLabels(ids, adding = new)
    name = ""
  }
  Sheet(stringResource(R.string.labels), close) {
    FlowRow(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
      state.labels.forEach { label ->
        val isOn = chosen.isNotEmpty() && chosen.all { label.name in it.labels }
        FilterChip(
          isOn,
          {
            haptics.select()
            app.transfers.setLabels(ids, if (isOn) null else label.name, if (isOn) label.name else null)
          },
          { Text(label.name) }, leadingIcon = { Icon(painterResource(if (isOn) R.drawable.ic_check else R.drawable.ic_label), null, Modifier.size(18.dp)) })
      }
    }
    OutlinedTextField(
      name, { name = it }, Modifier.fillMaxWidth(), label = { Text(stringResource(R.string.new_label)) }, placeholder = { Text("Linux ISOs") }, singleLine = true,
      shape = MaterialTheme.shapes.large, trailingIcon = { IconButton(::add, enabled = name.isNotBlank()) { Icon(painterResource(R.drawable.ic_add), stringResource(R.string.add)) } },
      keyboardOptions = KeyboardOptions(KeyboardCapitalization.Sentences, imeAction = ImeAction.Done), keyboardActions = KeyboardActions(onDone = { add() }))
    Button(close, Modifier.fillMaxWidth()) { Text(stringResource(R.string.done)) }
  }
}

@Composable
fun SortSheet(app: AppModel, close: () -> Unit) {
  val prefs by app.swirl.prefs.state.collectAsStateWithLifecycle()
  val settings by app.settings.state.collectAsStateWithLifecycle()
  Sheet(stringResource(R.string.sort_by), close) {
    Group {
      row { SwitchRow(stringResource(R.string.reverse_order), prefs.isSortReversed, icon = R.drawable.ic_swap) { app.swirl.prefs.update { copy(isSortReversed = it) } } }
      row { SwitchRow(stringResource(R.string.compact_rows), settings.compactRows, icon = R.drawable.ic_rows) { app.settings.set(EngineSettings::compactRows, it) } }
    }
    Group {
      SortKey.entries.forEach { key ->
        act(sortIcon(key), app.getString(key.title), isChecked = prefs.sort == key) {
          if (prefs.sort != key) app.felt.tryEmit(Haptic.Select)
          app.swirl.prefs.update { copy(sort = key) }
          close()
        }
      }
    }
  }
}

internal fun sortIcon(key: SortKey) = when (key) {
  SortKey.queue -> R.drawable.ic_queue
  SortKey.title -> R.drawable.ic_text_size
  SortKey.progress -> R.drawable.ic_download_done
  SortKey.priority -> R.drawable.ic_double_up
  SortKey.status -> R.drawable.ic_info
  SortKey.size, SortKey.uploaded -> R.drawable.ic_hard_drive
  SortKey.downloadRate -> R.drawable.ic_arrow_down
  SortKey.uploadRate -> R.drawable.ic_arrow_up
  SortKey.eta -> R.drawable.ic_timer
  SortKey.seeds, SortKey.peers -> R.drawable.ic_group
  SortKey.ratio -> R.drawable.ic_contrast
  SortKey.added -> R.drawable.ic_calendar
  SortKey.labels -> R.drawable.ic_label
  SortKey.category -> R.drawable.ic_folder
}

/** Every filter, label and tracker with how many transfers it has. */
@Composable
fun FiltersSheet(app: AppModel, close: () -> Unit) {
  if (!isMaterial) return AppleFilters(app, close)
  val state by app.transfers.state.collectAsStateWithLifecycle()
  val haptics = LocalHaptics.current
  @Composable
  fun FilterRow(filter: Filter, icon: Int, title: String, count: Int, remove: (() -> Unit)? = null) {
    val isChosen = app.filter == filter
    Row(
      title, Modifier.clickable(role = Role.RadioButton) {
        if (!isChosen) haptics.select()
        app.filter = filter
        close()
      },
      icon = icon, iconColor = if (isChosen) MaterialTheme.colorScheme.primary else MaterialTheme.colorScheme.onSurfaceVariant,
    ) {
      Row(verticalAlignment = Alignment.CenterVertically) {
        if (isChosen) Icon(painterResource(R.drawable.ic_check), stringResource(R.string.on), Modifier.padding(end = 8.dp), MaterialTheme.colorScheme.primary)
        Text(Format.number(count), color = MaterialTheme.colorScheme.onSurfaceVariant, style = MaterialTheme.typography.labelLarge)
        if (remove != null) IconButton(remove) { Icon(painterResource(R.drawable.ic_cancel), stringResource(R.string.remove_label_everywhere), tint = MaterialTheme.colorScheme.outline) }
      }
    }
  }
  val categories = categoriesOf(app)
  Sheet(stringResource(R.string.filters), close) {
    Group { Filter.Kind.entries.forEach { kind -> row { FilterRow(kind, kind.icon, stringResource(kind.title), state.torrents.count(kind::matches)) } } }
    if (categories.isNotEmpty()) Group(title = stringResource(R.string.categories)) {
      categories.forEach { category -> row { FilterRow(Filter.Category(category.id), R.drawable.ic_folder, category.name, state.torrents.count { it.category == category.id }) } }
    }
    if (state.labels.isNotEmpty()) Group(title = stringResource(R.string.labels)) {
      state.labels.forEach { label ->
        row {
          FilterRow(Filter.Label(label.name), R.drawable.ic_label, label.name, label.count) {
            if (app.filter == Filter.Label(label.name)) app.filter = Filter.Kind.All
            app.transfers.setLabels(state.torrents.map { it.id }, removing = label.name)
          }
        }
      }
    }
    if (state.trackers.isNotEmpty()) Group(title = stringResource(R.string.trackers)) {
      state.trackers.forEach { tracker -> row { FilterRow(Filter.Tracker(tracker.host), R.drawable.ic_tracker, tracker.host, tracker.count) } }
    }
  }
}

/** The whole session at a glance, with the controls for all of it. */
@Composable
fun OverviewSheet(app: AppModel, close: () -> Unit) {
  if (!isMaterial) return AppleOverview(app, close)
  val state by app.transfers.state.collectAsStateWithLifecycle()
  val media by app.swirl.media.items.collectAsStateWithLifecycle()
  val settings by app.settings.state.collectAsStateWithLifecycle()
  val stats = state.statistics
  Sheet(null, close) {
    Row(Modifier.fillMaxWidth().padding(horizontal = 8.dp), Arrangement.spacedBy(20.dp), Alignment.CenterVertically) {
      FillingArrow(92.dp, state.overallProgress)
      Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
        Text(state.overallProgress?.let { Format.percent(it, true) } ?: stringResource(R.string.all_calm), style = MaterialTheme.typography.headlineMediumEmphasized)
        Speed(R.drawable.ic_arrow_down, stats.downloadRate + media.sumOf { it.bytesPerSecond }, LocalStatusColors.current.download, stringResource(R.string.download_speed))
        Speed(R.drawable.ic_arrow_up, stats.uploadRate, LocalStatusColors.current.upload, stringResource(R.string.upload_speed))
      }
    }
    Row(horizontalArrangement = Arrangement.spacedBy(12.dp)) {
      FilledTonalButton({ app.transfers.pauseAll() }, Modifier.weight(1f)) { IconAndText(R.drawable.ic_pause, stringResource(R.string.pause_all)) }
      FilledTonalButton({ app.transfers.resumeAll() }, Modifier.weight(1f)) { IconAndText(R.drawable.ic_play, stringResource(R.string.resume_all)) }
    }
    Group {
      row {
        SwitchRow(
          stringResource(R.string.alternative_limits), settings.alternativeSpeedsEnabled,
          "↓ ${Format.number(settings.alternativeDownloadLimit)} · ↑ ${Format.number(settings.alternativeUploadLimit)} ${stringResource(R.string.kbps_unit)}",
          if (settings.alternativeSpeedsEnabled) R.drawable.ic_turtle_fill else R.drawable.ic_turtle) { app.settings.set(EngineSettings::alternativeSpeedsEnabled, it) }
      }
    }
    Group(title = stringResource(R.string.session)) {
      row { InfoRow(stringResource(R.string.downloaded), Format.bytes(stats.sessionDownloaded), icon = R.drawable.ic_arrow_circle_down) }
      row { InfoRow(stringResource(R.string.uploaded), Format.bytes(stats.sessionUploaded), icon = R.drawable.ic_arrow_circle_up) }
      row { InfoRow(stringResource(R.string.active), Format.number(state.torrents.count(Filter.Kind.Active::matches)), icon = R.drawable.ic_bolt) }
      row { InfoRow(stringResource(R.string.completed), Format.number(state.torrents.count { it.isComplete }), icon = R.drawable.ic_check_circle) }
      row { InfoRow(stringResource(R.string.dht_nodes), Format.number(stats.dhtNodes), icon = R.drawable.ic_connection) }
      row {
        InfoRow(
          stringResource(R.string.port), if (stats.isListening) stats.listenPort.toString() else stringResource(R.string.not_listening),
          valueColor = if (stats.isListening) LocalStatusColors.current.upload else LocalStatusColors.current.warning, icon = R.drawable.ic_router)
      }
    }
    StorageRow(app, Modifier.padding(horizontal = 16.dp))
  }
}
