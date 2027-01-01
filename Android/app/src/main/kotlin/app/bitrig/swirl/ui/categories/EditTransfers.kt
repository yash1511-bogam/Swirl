package app.bitrig.swirl.ui.categories

import androidx.annotation.StringRes
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.pluralStringResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import app.bitrig.swirl.R
import app.bitrig.swirl.engine.BatchStatus
import app.bitrig.swirl.engine.Torrent
import app.bitrig.swirl.engine.TransferCategory
import app.bitrig.swirl.engine.TransferPriority
import app.bitrig.swirl.feel.LocalHaptics
import app.bitrig.swirl.system.Format
import app.bitrig.swirl.ui.AppModel
import app.bitrig.swirl.ui.add.Note
import app.bitrig.swirl.ui.detail.RatioRow
import app.bitrig.swirl.ui.parts.Bar
import app.bitrig.swirl.ui.parts.Button
import app.bitrig.swirl.ui.parts.ChoiceRow
import app.bitrig.swirl.ui.parts.FilledTonalButton
import app.bitrig.swirl.ui.parts.Group
import app.bitrig.swirl.ui.parts.LocalMayChange
import app.bitrig.swirl.ui.parts.Row
import app.bitrig.swirl.ui.parts.Sheet
import app.bitrig.swirl.ui.parts.StepperRow
import app.bitrig.swirl.ui.parts.SwitchRow
import app.bitrig.swirl.ui.parts.TextDialog
import app.bitrig.swirl.ui.parts.title
import app.bitrig.swirl.ui.shell.rememberFolderPicker
import kotlinx.coroutines.launch

/**
 * Edit Transfers, as on the Mac and the iPhone: the category of one or many transfers, with or without its place and settings, their
 * labels, priority, order of pieces, speed limits, seeding goals and folder, all at once. What Changes says before anything happens what
 * would change, and for how many. It runs as one batch in the engine, on the server while one is shown: the sheet follows it with Stop,
 * then says what changed, what didn't and why, with Undo. Closed while it runs, the notice at the edge of the screen goes on with it
 * (BatchNews.kt).
 */
@Composable
fun EditTransfersSheet(app: AppModel, ids: Set<String>, close: () -> Unit) {
  val transfers by app.transfers.state.collectAsStateWithLifecycle()
  val state by app.swirl.categories.state.collectAsStateWithLifecycle()
  val haptics = LocalHaptics.current
  val scope = rememberCoroutineScope()
  val chosen = transfers.torrents.filter { it.id in ids }
  var edit by remember { mutableStateOf(TransferEdit()) }
  // The batch it started, and the notice that follows it too.
  var started by remember { mutableStateOf<Pair<String, Long?>?>(null) }
  var isStarting by remember { mutableStateOf(false) }
  var isNaming by remember { mutableStateOf(false) }
  // Changing them is controlling them, which a server only takes from a device that may.
  val mayAct = mayMoveIntoCategories(app)
  val pickFolder = rememberFolderPicker(app, server = true) { path -> if (path != null) edit = edit.copy(folder = path) }
  val title = stringResource(R.string.edit_transfers)
  val batch = started
  if (batch == null && chosen.isEmpty()) return close()

  fun start() {
    val wanted = chosen.map { it.id }
    val change = edit
    if (wanted.isEmpty() || change.isEmpty || isStarting || !mayAct) return
    isStarting = true
    haptics.select()
    BatchNotices.begin(title, state.batches)
    val serial = BatchNotices.started.value?.serial
    scope.launch {
      val id = app.swirl.categories.startChange(wanted, change.json())
      isStarting = false
      if (id == null) {
        // What the engine or the server refused was shown already, and the choices stay as they are.
        serial?.let(BatchNotices::end)
        haptics.failure()
      } else {
        serial?.let { BatchNotices.found(it, id) }
        started = id to serial
      }
    }
  }

  fun undo(id: String, serial: Long?) {
    haptics.select()
    // The notice says that it's undone, rather than offering it again.
    serial?.let(BatchNotices::undoing)
    app.swirl.categories.undo(id)
    close()
  }

  Sheet(title, close, bottom = {
    if (batch != null) {
      val status = state.batches.firstOrNull { it.id == batch.first }
      if (status != null && !status.isFinished && mayAct) {
        FilledTonalButton({ app.swirl.categories.cancel(status.id) }, Modifier.fillMaxWidth()) { Text(stringResource(R.string.stop)) }
      }
      if (status != null && status.isFinished && status.canUndo && status.outcome().first > 0 && mayAct) {
        FilledTonalButton({ undo(status.id, batch.second) }, Modifier.fillMaxWidth()) { Text(stringResource(R.string.undo)) }
      }
      Button(close, Modifier.fillMaxWidth()) { Text(stringResource(R.string.done)) }
    } else {
      Button(::start, Modifier.fillMaxWidth(), enabled = mayAct && !isStarting && !edit.isEmpty && chosen.isNotEmpty()) { Text(stringResource(R.string.apply_change)) }
    }
  }) {
    if (batch != null) {
      Following(state.batches.firstOrNull { it.id == batch.first }, chosen.size, transfers.torrents)
      return@Sheet
    }
    if (!mayAct) Note(stringResource(R.string.remote_transfers_look_only, app.swirl.remote.chosenServer?.name.orEmpty()), isWarning = true)
    // Its rows show what's set without taking a touch on a server that this device may only look at.
    androidx.compose.runtime.CompositionLocalProvider(LocalMayChange provides mayAct) {
      Choices(app, chosen, state.settings.categories, edit, { edit = it }, pickFolder) { isNaming = true }
    }
  }
  if (isNaming) {
    TextDialog(stringResource(R.string.new_label), "", stringResource(R.string.label_name), stringResource(R.string.add), { isNaming = false }, hint = "Linux ISOs") {
      isNaming = false
      edit = edit.withLabel(it, LabelChoice.Add)
    }
  }
}

/** Everything that can be changed, and what it would change. */
@Composable
private fun Choices(
  app: AppModel, chosen: List<Torrent>, categories: List<TransferCategory>, edit: TransferEdit, change: (TransferEdit) -> Unit, pickFolder: () -> Unit, name: () -> Unit,
) {
  val noChange = stringResource(R.string.no_change)
  val on = stringResource(R.string.on)
  val off = stringResource(R.string.off)
  val mayChange = LocalMayChange.current
  val header = if (chosen.size == 1) chosen[0].name else pluralStringResource(R.plurals.transfer_count, chosen.size, chosen.size)
  val note = when (val id = edit.category) {
    null -> null
    "" -> stringResource(R.string.edit_leaves_category)
    else -> if (!edit.appliesSettings) stringResource(R.string.edit_only_category) else {
      val folder = categories.firstOrNull { it.id == id }?.movingFolder()
      listOfNotNull(folder?.let { stringResource(R.string.edit_files_move_to, folderName(it)) }, stringResource(R.string.edit_takes_settings)).joinToString(" ")
    }
  }
  Group(title = header, footer = note) {
    row {
      ChoiceRow(stringResource(R.string.watch_category), listOf<String?>(null, "") + categories.map { it.id }, edit.category, { id ->
        when (id) {
          null -> noChange
          "" -> stringResource(R.string.no_category)
          else -> categories.firstOrNull { it.id == id }?.name?.ifBlank { null } ?: stringResource(R.string.removed_category)
        }
      }) { change(edit.copy(category = it)) }
    }
    if (!edit.category.isNullOrEmpty()) row { SwitchRow(stringResource(R.string.also_use_settings), edit.appliesSettings) { change(edit.copy(appliesSettings = it)) } }
  }

  val transfers by app.transfers.state.collectAsStateWithLifecycle()
  val names = (transfers.labels.map { it.name } + edit.labels.keys).distinct().sortedWith(String.CASE_INSENSITIVE_ORDER)
  Group(title = stringResource(R.string.labels)) {
    names.forEach { label ->
      row {
        val count = chosen.count { label in it.labels }
        ChoiceRow(
          label, LabelChoice.entries, edit.labels[label] ?: LabelChoice.Keep, { stringResource(labelChoiceName(it)) },
          detail = stringResource(R.string.of_amount, Format.number(count), Format.number(chosen.size)),
        ) { change(edit.withLabel(label, it)) }
      }
    }
    row {
      Row(
        stringResource(R.string.new_label_dots), Modifier.clickable(mayChange, role = Role.Button, onClick = name), icon = R.drawable.ic_add,
        iconColor = MaterialTheme.colorScheme.primary, isEnabled = mayChange)
    }
  }

  Group {
    row {
      ChoiceRow(stringResource(R.string.priority), listOf<TransferPriority?>(null) + TransferPriority.entries, edit.priority?.let(TransferPriority::of), { priority ->
        priority?.let { stringResource(it.title) } ?: noChange
      }) { change(edit.copy(priority = it?.raw)) }
    }
    row {
      ChoiceRow(stringResource(R.string.sequential), listOf(null, true, false), edit.sequential, { if (it == null) noChange else if (it) on else off }) {
        change(edit.copy(sequential = it))
      }
    }
  }

  Group(title = stringResource(R.string.speed_limits)) {
    row { SwitchRow(stringResource(R.string.edit_change_limits), edit.changesLimits) { change(edit.copy(changesLimits = it)) } }
    if (edit.changesLimits) {
      row { SwitchRow(stringResource(R.string.limit_download), edit.downloadLimit != null) { isOn -> change(edit.copy(downloadLimit = if (isOn) 1_000 * 1024 else null)) } }
      edit.downloadLimit?.let { bytes -> row { LimitRow(stringResource(R.string.download_limit), bytes) { change(edit.copy(downloadLimit = it)) } } }
      row { SwitchRow(stringResource(R.string.limit_upload), edit.uploadLimit != null) { isOn -> change(edit.copy(uploadLimit = if (isOn) 100 * 1024 else null)) } }
      edit.uploadLimit?.let { bytes -> row { LimitRow(stringResource(R.string.upload_limit), bytes) { change(edit.copy(uploadLimit = it)) } } }
    }
  }

  Group(title = stringResource(R.string.seeding_goals)) {
    row { SwitchRow(stringResource(R.string.edit_change_goals), edit.changesGoals) { change(edit.copy(changesGoals = it)) } }
    if (edit.changesGoals) {
      row { SwitchRow(stringResource(R.string.stop_at_ratio), edit.ratio != null) { isOn -> change(edit.copy(ratio = if (isOn) 2.0 else null)) } }
      edit.ratio?.let { ratio -> row { RatioRow(ratio) { change(edit.copy(ratio = it)) } } }
      row { SwitchRow(stringResource(R.string.stop_after_time), edit.minutes != null) { isOn -> change(edit.copy(minutes = if (isOn) 24 * 60 else null)) } }
      edit.minutes?.let { minutes ->
        row {
          val hours = (minutes / 60).coerceAtLeast(1)
          StepperRow(stringResource(R.string.seeding_time), hours, 1..720, detail = pluralStringResource(R.plurals.hours_count, hours, hours)) {
            change(edit.copy(minutes = it * 60))
          }
        }
      }
    }
  }

  Group(footer = stringResource(R.string.edit_folder_note)) {
    row {
      val folder = edit.folder
      ChoiceRow(stringResource(R.string.move_files_title), listOf(false, true), folder != null, { isChosen ->
        if (!isChosen) noChange else folder?.let(::folderName) ?: stringResource(R.string.choose_folder)
      }, icon = R.drawable.ic_move) { isChosen -> if (isChosen) pickFolder() else change(edit.copy(folder = null)) }
    }
  }

  val lines = edit.preview(chosen, categories)
  if (lines.isNotEmpty()) {
    val total = chosen.size
    val words = lines.map { line -> lineWords(line, edit, categories) to stringResource(R.string.changes_of, line.changes, total) }
    Group(title = stringResource(R.string.what_changes)) {
      words.forEach { (part, count) ->
        row { Row(part.first, Modifier.semantics(mergeDescendants = true) {}, listOfNotNull(part.second, count).joinToString(" · ")) }
      }
    }
  }
}

/** What a line of What Changes is about, and what it becomes. */
@Composable
private fun lineWords(line: EditLine, edit: TransferEdit, categories: List<TransferCategory>): Pair<String, String?> {
  val none = stringResource(R.string.none)
  return when (line.part) {
    EditPart.Category -> stringResource(R.string.watch_category) to when (val id = edit.category) {
      "" -> stringResource(R.string.no_category)
      else -> categories.firstOrNull { it.id == id }?.name?.ifBlank { null } ?: stringResource(R.string.removed_category)
    }
    EditPart.Place -> stringResource(R.string.edit_files_move_to, categories.firstOrNull { it.id == edit.category }?.movingFolder()?.let(::folderName).orEmpty()) to null
    EditPart.Add -> stringResource(R.string.add) to edit.adding.joinToString(", ")
    EditPart.Remove -> stringResource(R.string.remove) to edit.removing.joinToString(", ")
    EditPart.Priority -> stringResource(R.string.priority) to edit.priority?.let { stringResource(TransferPriority.of(it).title) }
    EditPart.Sequential -> stringResource(R.string.sequential) to stringResource(if (edit.sequential == true) R.string.on else R.string.off)
    EditPart.Limits -> stringResource(R.string.speed_limits) to listOf(
      stringResource(R.string.title_value, stringResource(R.string.download_limit), edit.downloadLimit?.let { Format.rate(it.toDouble()) } ?: none),
      stringResource(R.string.title_value, stringResource(R.string.upload_limit), edit.uploadLimit?.let { Format.rate(it.toDouble()) } ?: none),
    ).joinToString(" · ")
    EditPart.Goals -> stringResource(R.string.seeding_goals) to listOfNotNull(
      edit.ratio?.let { stringResource(R.string.title_value, stringResource(R.string.ratio), Format.ratio(it)) },
      edit.minutes?.let { (it / 60).coerceAtLeast(1) }?.let { pluralStringResource(R.plurals.hours_count, it, it) },
    ).ifEmpty { listOf(none) }.joinToString(" · ")
    EditPart.Folder -> stringResource(R.string.move_files_title) to edit.folder?.let(::folderName)
  }
}

@StringRes
private fun labelChoiceName(choice: LabelChoice) = when (choice) {
  LabelChoice.Keep -> R.string.no_change
  LabelChoice.Add -> R.string.add
  LabelChoice.Remove -> R.string.remove
}

/** How far the batch got, and then what changed, what didn't and why. Stop and Undo are below it. */
@Composable
private fun Following(status: BatchStatus?, total: Int, torrents: List<Torrent>) {
  val (changed, failed) = status?.outcome() ?: (0 to 0)
  val words = when {
    status == null -> stringResource(R.string.changing_of, 0, total)
    !status.isFinished -> stringResource(if (status.movesFiles) R.string.moving_files_of else R.string.changing_of, status.done, status.total)
    status.wasCancelled -> stringResource(R.string.stopped_after_of, changed, status.total)
    failed > 0 -> pluralStringResource(R.plurals.batch_changed_not, changed, changed, failed)
    else -> stringResource(R.string.transfers_changed, changed)
  }
  val isRunning = status?.isFinished != true
  Group(footer = if (isRunning) stringResource(R.string.batch_goes_on) else null) {
    row {
      // TalkBack says how far it got, and how it ended.
      Row(words, Modifier.semantics { liveRegion = LiveRegionMode.Polite }, below = {
        if (isRunning) Bar(status?.fraction ?: 0.0, MaterialTheme.colorScheme.primary, Modifier.padding(top = 8.dp), isMoving = true)
      })
    }
  }
  if (status != null && status.failures.isNotEmpty()) {
    val names = torrents.associate { it.id to it.name }
    val unnamed = stringResource(R.string.transfer)
    val failures = status.failures.map { (id, reason) -> (names[id] ?: unnamed) to reason }.sortedWith(compareBy(String.CASE_INSENSITIVE_ORDER) { it.first })
    Group(title = stringResource(R.string.batch_failed, failed)) {
      failures.forEach { (name, reason) -> row { Row(name, Modifier.semantics(mergeDescendants = true) {}, reason) } }
    }
  }
}
