package app.bitrig.swirl.ui.cloud

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.pluralStringResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import app.bitrig.swirl.R
import app.bitrig.swirl.engine.CloudLocation
import app.bitrig.swirl.engine.NamedChoice
import app.bitrig.swirl.engine.SyncPairInfo
import app.bitrig.swirl.engine.SyncPlanInfo
import app.bitrig.swirl.engine.SyncStepInfo
import app.bitrig.swirl.system.Folders
import app.bitrig.swirl.ui.AppModel
import app.bitrig.swirl.ui.add.ActRow
import app.bitrig.swirl.ui.add.MainButton
import app.bitrig.swirl.ui.add.Note
import app.bitrig.swirl.ui.parts.AlertDialog
import app.bitrig.swirl.ui.parts.Bar
import app.bitrig.swirl.ui.parts.ChoiceRow
import app.bitrig.swirl.ui.parts.Group
import app.bitrig.swirl.ui.parts.LinkRow
import app.bitrig.swirl.ui.parts.Row
import app.bitrig.swirl.ui.parts.Sheet
import app.bitrig.swirl.ui.parts.SwitchRow
import app.bitrig.swirl.ui.parts.TextButton
import app.bitrig.swirl.ui.shell.rememberFolderPicker
import app.bitrig.swirl.ui.theme.LocalStatusColors

/**
 * Folders on this device kept in step with folders of one connection, in one direction, and what a sync would do before it
 * does it. Scheduled syncs run while Swirl runs, when the queue's conditions let transfers go.
 */
@Composable
fun SyncSheet(app: AppModel, location: CloudLocation, close: () -> Unit) {
  val state by app.swirl.manage.sync.collectAsStateWithLifecycle()
  val cloud by app.swirl.cloud.state.collectAsStateWithLifecycle()
  var isAdding by remember { mutableStateOf(false) }
  var open by remember { mutableStateOf<String?>(null) }
  val place = cloud.accounts.firstOrNull { it.id == location.account }?.name.orEmpty()
  val pairs = state.pairs.filter { it.location.account == location.account }
  val shown = pairs.firstOrNull { it.id == open }
  if (shown != null) return SyncPairSheet(app, shown, state.schedules, place) { open = null }
  if (isAdding) return AddSyncSheet(app, location, place, state.directions, state.schedules, state.hasTrash) { isAdding = false }
  Sheet(stringResource(R.string.keep_folders_in_step), close) {
    if (pairs.isEmpty()) Note(stringResource(R.string.keep_in_step_note))
    else Group {
      pairs.forEach { pair -> row { LinkRow(title(pair, place), status(pair, state.schedules), if (pair.isUpload) R.drawable.ic_upload else R.drawable.ic_download) { open = pair.id } } }
    }
    Group(footer = stringResource(R.string.keep_in_step_schedule_note)) { row { ActRow(stringResource(R.string.add_folder), R.drawable.ic_create_folder) { isAdding = true } } }
  }
}

private fun title(pair: SyncPairInfo, place: String): String {
  val there = if (pair.location.path.isEmpty()) place else "$place › ${pair.location.path.replace("/", " › ")}"
  return if (pair.isUpload) "${pair.name} → $there" else "$there → ${pair.name}"
}

private fun status(pair: SyncPairInfo, schedules: List<NamedChoice>): String =
  pair.lastResult ?: schedules.firstOrNull { it.id == pair.schedule }?.name() ?: pair.schedule

/** One folder kept in step: its choices, what a sync would do, and running it. */
@Composable
private fun SyncPairSheet(app: AppModel, pair: SyncPairInfo, schedules: List<NamedChoice>, place: String, close: () -> Unit) {
  val sync = app.swirl.manage
  var isConfirming by remember { mutableStateOf(false) }
  val plan = pair.plan
  Sheet(pair.name, close, bottom = {
    val progress = pair.progress
    if (progress != null) MainButton(stringResource(R.string.stop), R.drawable.ic_stop) { sync.cancel(pair.id) }
    else MainButton(stringResource(R.string.sync_now), R.drawable.ic_sync) {
      if (plan != null && (plan.replacementCount > 0 || plan.deletionCount > 0)) isConfirming = true else sync.run(pair.id, false)
    }
  }) {
    Note(title(pair, place))
    pair.progress?.let { progress ->
      Column(Modifier.fillMaxWidth().semantics(mergeDescendants = true) {}, Arrangement.spacedBy(6.dp)) {
        Bar(progress.fraction.toDouble(), LocalStatusColors.current.upload, isMoving = true)
        Text(stringResource(R.string.sync_files_of, progress.done, progress.total) + (progress.current?.let { " · $it" } ?: ""), style = MaterialTheme.typography.bodySmall, maxLines = 1, overflow = TextOverflow.MiddleEllipsis)
      }
    }
    pair.lastResult?.let { Note(it, isProblem = pair.lastFailed) }
    pair.problem?.let { Note(it, isProblem = true) }
    Group(footer = optionsNote(pair.isUpload, pair.deletesToTrash)) {
      row { SwitchRow(stringResource(R.string.replace_changed_files), pair.replacesChanged) { sync.updateSync(pair.id, replacesChanged = it) } }
      row { SwitchRow(stringResource(R.string.delete_whats_deleted), pair.mirrorsDeletions) { sync.updateSync(pair.id, mirrorsDeletions = it) } }
      row { SwitchRow(stringResource(R.string.include_hidden_files), pair.includesHidden) { sync.updateSync(pair.id, includesHidden = it) } }
      if (schedules.isNotEmpty()) row {
        ChoiceRow(stringResource(R.string.schedule), schedules, schedules.firstOrNull { it.id == pair.schedule } ?: schedules.first(), { it.name() }) {
          sync.updateSync(pair.id, schedule = it.id)
        }
      }
    }
    Group {
      row { ActRow(stringResource(R.string.look_at_what_would_happen), R.drawable.ic_search) { sync.preview(pair.id) } }
    }
    if (pair.isPlanning) Note(stringResource(R.string.looking_at_both_folders))
    plan?.let { PlanGroups(it, pair.deletesToTrash) }
    Group(footer = stringResource(R.string.stop_keeping_in_step_note)) {
      row {
        ActRow(stringResource(R.string.stop_keeping_in_step), R.drawable.ic_remove) {
          sync.removeSync(pair.id)
          close()
        }
      }
    }
  }
  if (isConfirming && plan != null) AlertDialog(
    { isConfirming = false },
    {
      TextButton({
        isConfirming = false
        sync.run(pair.id, true)
      }) { Text(stringResource(R.string.replace_and_delete), color = MaterialTheme.colorScheme.error) }
    },
    dismissButton = {
      TextButton({
        isConfirming = false
        sync.run(pair.id, false)
      }) { Text(stringResource(R.string.only_copy_whats_new)) }
    },
    title = { Text(stringResource(R.string.replace_and_delete_title)) },
    text = { Text(confirmation(plan, pair.deletesToTrash)) },
  )
}

@Composable
private fun confirmation(plan: SyncPlanInfo, deletesToTrash: Boolean): String = listOfNotNull(
  if (plan.replacementCount > 0) stringResource(R.string.files_replaced, plan.replacementCount) else null,
  if (plan.deletionCount > 0) stringResource(if (deletesToTrash) R.string.files_to_trash else R.string.files_deleted_for_good, plan.deletionCount) else null,
).joinToString(" ")

@Composable
private fun optionsNote(isUpload: Boolean, deletesToTrash: Boolean): String {
  val usual = stringResource(R.string.sync_options_note)
  return if (!isUpload && !deletesToTrash) usual + " " + stringResource(R.string.no_trash_note) else usual
}

/** What a sync would do, by what happens to each file. */
@Composable
private fun PlanGroups(plan: SyncPlanInfo, deletesToTrash: Boolean) {
  Note(plan.total)
  StepGroup(stringResource(R.string.copied), plan.copies, plan.copyCount)
  StepGroup(stringResource(R.string.sync_replaced), plan.replacements, plan.replacementCount)
  StepGroup(stringResource(if (deletesToTrash) R.string.sync_moved_to_trash else R.string.sync_deleted), plan.deletions, plan.deletionCount)
  StepGroup(stringResource(R.string.sync_left), plan.left, plan.leftCount)
  if (plan.unchanged > 0) Note(stringResource(R.string.already_in_step, plan.unchanged))
}

@Composable
private fun StepGroup(title: String, steps: List<SyncStepInfo>, count: Int) {
  if (count == 0) return
  val more = count - steps.size
  Group(title = "$title ($count)", footer = if (more > 0) pluralStringResource(R.plurals.and_more, more, more) else null) {
    steps.forEach { step -> row { Row(step.path, detail = step.explanation) } }
  }
}

/** A folder on this device, which way, what may happen, and when. */
@Composable
private fun AddSyncSheet(
  app: AppModel, location: CloudLocation, place: String, directions: List<NamedChoice>, schedules: List<NamedChoice>, hasTrash: Boolean, close: () -> Unit,
) {
  var folder by remember { mutableStateOf<String?>(null) }
  var direction by remember { mutableStateOf(directions.firstOrNull()?.id ?: "upload") }
  var schedule by remember { mutableStateOf(schedules.firstOrNull()?.id ?: "manual") }
  var replaces by remember { mutableStateOf(false) }
  var mirrors by remember { mutableStateOf(false) }
  var hidden by remember { mutableStateOf(false) }
  val pick = rememberFolderPicker(app, server = true) { path -> if (path != null) folder = path }
  val context = androidx.compose.ui.platform.LocalContext.current
  // While a server is shown, the folder is the server's, which it names itself.
  val chosen by app.swirl.remote.chosen.collectAsStateWithLifecycle()
  val server = chosen?.let { app.swirl.remote.chosenServer?.name?.ifBlank { null } ?: stringResource(R.string.unknown) }
  Sheet(stringResource(R.string.keep_a_folder_in_step), close, bottom = {
    MainButton(stringResource(R.string.add), R.drawable.ic_check, folder != null) {
      folder?.let { app.swirl.manage.addSync(it, location, direction, replaces, mirrors, hidden, schedule) }
      close()
    }
  }) {
    Group {
      row {
        LinkRow(
          server?.let { stringResource(R.string.remote_folder_on_server, it) } ?: stringResource(R.string.folder_on_this_device),
          folder?.let { if (server != null) it else Folders.title(context, it) } ?: stringResource(R.string.choose_folder), R.drawable.ic_folder) { pick() }
      }
      row { Row(stringResource(R.string.in_the_cloud), detail = if (location.path.isEmpty()) place else "$place › ${location.path.replace("/", " › ")}", icon = R.drawable.ic_cloud_upload) }
      if (directions.isNotEmpty()) row {
        ChoiceRow(stringResource(R.string.direction), directions, directions.firstOrNull { it.id == direction } ?: directions.first(), { it.name() }) { direction = it.id }
      }
      if (schedules.isNotEmpty()) row {
        ChoiceRow(stringResource(R.string.schedule), schedules, schedules.firstOrNull { it.id == schedule } ?: schedules.first(), { it.name() }) { schedule = it.id }
      }
    }
    Group(footer = optionsNote(direction == "upload", hasTrash)) {
      row { SwitchRow(stringResource(R.string.replace_changed_files), replaces) { replaces = it } }
      row { SwitchRow(stringResource(R.string.delete_whats_deleted), mirrors) { mirrors = it } }
      row { SwitchRow(stringResource(R.string.include_hidden_files), hidden) { hidden = it } }
    }
    Note(stringResource(R.string.keep_in_step_schedule_note), Modifier.padding(top = 4.dp))
  }
}
