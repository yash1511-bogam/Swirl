package app.bitrig.swirl.ui.categories

import androidx.compose.foundation.border
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.selection.selectable
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.pluralStringResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.input.KeyboardCapitalization
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import app.bitrig.swirl.R
import app.bitrig.swirl.engine.AfterwardsActions
import app.bitrig.swirl.engine.CategoryQueueRules
import app.bitrig.swirl.engine.CloudAccount
import app.bitrig.swirl.engine.CloudLocation
import app.bitrig.swirl.engine.FileSkipRules
import app.bitrig.swirl.engine.SeedingGoals
import app.bitrig.swirl.engine.TransferCategory
import app.bitrig.swirl.engine.TransferPriority
import app.bitrig.swirl.engine.UnpackPlace
import app.bitrig.swirl.feel.LocalHaptics
import app.bitrig.swirl.store.SaveLocation
import app.bitrig.swirl.system.Folders
import app.bitrig.swirl.ui.AppModel
import app.bitrig.swirl.ui.add.CloudFolderSheet
import app.bitrig.swirl.ui.add.PlaceRow
import app.bitrig.swirl.ui.add.placeName
import app.bitrig.swirl.ui.detail.RatioRow
import app.bitrig.swirl.ui.detail.SpeedLimitLine
import app.bitrig.swirl.ui.parts.AlertDialog
import app.bitrig.swirl.ui.parts.ChoiceRow
import app.bitrig.swirl.ui.parts.Empty
import app.bitrig.swirl.ui.parts.FilterChip
import app.bitrig.swirl.ui.parts.Group
import app.bitrig.swirl.ui.parts.LinkRow
import app.bitrig.swirl.ui.parts.ListPage
import app.bitrig.swirl.ui.parts.LoadingIndicator
import app.bitrig.swirl.ui.parts.LocalMayChange
import app.bitrig.swirl.ui.parts.Row
import app.bitrig.swirl.ui.parts.StepperRow
import app.bitrig.swirl.ui.parts.SwitchRow
import app.bitrig.swirl.ui.parts.TextButton
import app.bitrig.swirl.ui.parts.readable
import app.bitrig.swirl.ui.parts.title
import app.bitrig.swirl.ui.shell.rememberFolderPicker
import app.bitrig.swirl.ui.theme.isMaterial
import kotlinx.coroutines.delay

/** How long after the last change a category is saved, so that typing doesn't send every letter. */
private const val QUIET = 400L

/** The longest name a category can have here. Longer ones don't fit on a chip or in a menu anyway. */
private const val NAME = 200

/** One category with everything it keeps together: settings/category/<id>. Changes are saved as they're made. */
@Composable
fun CategoryEditor(app: AppModel, id: String, back: () -> Unit) {
  val store = app.swirl.categories
  val state by store.state.collectAsStateWithLifecycle()
  val saved = state.settings.category(id)
  if (saved == null) {
    // Before the engine has said what there is, nothing is known. Otherwise it was removed, here or by a backup.
    return ListPage(stringResource(R.string.watch_category), back) {
      item {
        if (state.settings.categories.isEmpty()) LoadingIndicator(Modifier.padding(top = 60.dp))
        else Empty(stringResource(R.string.removed_category), "", Modifier.fillMaxWidth().padding(top = 60.dp), R.drawable.ic_folder)
      }
    }
  }
  var draft by remember(id) { mutableStateOf(saved) }
  val latest by rememberUpdatedState(draft)
  var isRemoved by remember(id) { mutableStateOf(false) }
  // A server's category only takes changes from a device that manages it there; another one is shown as the server has it.
  val mayChange = mayChangeCategories(app)
  val mayKeep by rememberUpdatedState(mayChange)
  LaunchedEffect(saved, mayChange) { if (!mayChange) draft = saved }
  /** Saves what's there, but never a category that was removed meanwhile, nor an empty name, as on the iPhone. */
  fun keep(new: TransferCategory) {
    val stored = store.category(id)
    if (isRemoved || stored == null || !mayKeep) return
    val kept = if (new.name.isBlank()) new.copy(name = stored.name) else new
    if (kept != stored) store.save(kept)
  }
  LaunchedEffect(draft) {
    if (draft == store.category(id)) return@LaunchedEffect
    delay(QUIET)
    keep(draft)
  }
  // What was typed last isn't lost when the page closes at once.
  DisposableEffect(id) {
    onDispose { keep(latest) }
  }
  var isRemoving by remember { mutableStateOf(false) }
  fun edit(change: TransferCategory.() -> TransferCategory) {
    draft = draft.change()
  }
  val isNameTaken = state.settings.categories.any { it.id != id && it.name.trim().equals(draft.name.trim(), ignoreCase = true) }
  val nameProblem = when {
    draft.name.isBlank() -> stringResource(R.string.category_needs_name)
    isNameTaken -> stringResource(R.string.category_name_taken)
    else -> null
  }
  val lookOnly = lookOnlyCategoryWords(app, mayChange)
  CategoryListPage(draft.name.ifBlank { stringResource(R.string.watch_category) }, back, mayChange) {
    lookOnlyCategoryNote(lookOnly)
    item {
      Group(Modifier.readable(), footer = nameProblem) {
        row {
          FieldRow(
            stringResource(R.string.name), draft.name, { edit { copy(name = it.take(NAME)) } }, stringResource(R.string.category_name_hint),
            KeyboardOptions(KeyboardCapitalization.Words, imeAction = ImeAction.Done), isError = nameProblem != null)
        }
        row { ColourRow(draft.colour) { edit { copy(colour = it) } } }
      }
    }
    item { PlaceGroup(app, draft) { edit(it) } }
    item { LimitsGroup(draft) { edit(it) } }
    item { GoalsGroup(app, draft) { edit(it) } }
    item { AddingGroup(app, draft) { edit(it) } }
    item {
      val own = draft.skip
      Group(Modifier.readable(), stringResource(R.string.skip_title), stringResource(R.string.skip_note)) {
        row {
          ChoiceRow(stringResource(R.string.rules), listOf(false, true), own != null, { stringResource(if (it) R.string.its_own else R.string.usual) }) { isOwn ->
            edit { copy(skip = if (isOwn) skip ?: FileSkipRules() else null) }
          }
        }
        if (own != null) skipRows(own) { rules -> edit { copy(skip = rules) } }
      }
    }
    item { NamingGroup(app, draft) { edit(it) } }
    item { EndGroup(app, draft) { edit(it) } }
    item {
      Group(Modifier.readable()) {
        row { LinkRow(stringResource(R.string.remove_category), icon = R.drawable.ic_delete, iconColor = MaterialTheme.colorScheme.error, isEnabled = mayChange) { isRemoving = true } }
      }
    }
  }
  if (isRemoving) {
    val haptics = LocalHaptics.current
    // Its transfers stay, but the category and the rules that choose it can't be brought back.
    LaunchedEffect(Unit) { haptics.warning() }
    AlertDialog(
      { isRemoving = false },
      confirmButton = {
        TextButton({
          isRemoving = false
          // Nothing that was typed brings it back on the way out.
          isRemoved = true
          store.remove(id)
          back()
        }) { Text(stringResource(R.string.remove), color = MaterialTheme.colorScheme.error) }
      },
      dismissButton = { TextButton({ isRemoving = false }) { Text(stringResource(R.string.cancel)) } },
      title = { Text(stringResource(R.string.remove_category_title, draft.name)) }, text = { Text(stringResource(R.string.remove_category_note)) })
  }
}

/** The colours to choose from, as dots in a row. */
@Composable
private fun ColourRow(chosen: String, choose: (String) -> Unit) {
  val haptics = LocalHaptics.current
  val mayChange = LocalMayChange.current
  Row(stringResource(R.string.colour), isEnabled = mayChange, below = {
    FlowRow(Modifier.fillMaxWidth().padding(top = 8.dp), Arrangement.spacedBy(4.dp), Arrangement.spacedBy(4.dp)) {
      categoryColours.forEach { colour ->
        val isOn = colour == chosen
        val name = stringResource(colourName(colour))
        Box(
          Modifier.size(48.dp).selectable(isOn, mayChange, Role.RadioButton) {
            if (!isOn) haptics.select()
            choose(colour)
          }.semantics { contentDescription = name }, Alignment.Center,
        ) {
          Box(Modifier.size(34.dp).then(if (isOn) Modifier.border(2.5.dp, categoryColor(colour), CircleShape) else Modifier), Alignment.Center) {
            CategoryDot(colour, size = if (isOn) 24.dp else 28.dp)
          }
        }
      }
    }
  })
}

/** Where its files go, and where they wait until they're finished. */
@Composable
private fun PlaceGroup(app: AppModel, category: TransferCategory, edit: (TransferCategory.() -> TransferCategory) -> Unit) {
  val context = LocalContext.current
  val pickUnfinished = rememberFolderPicker(app, server = true) { path -> if (path != null) edit { copy(unfinishedFolder = path) } }
  val place = category.place?.location()
  Group(Modifier.readable(), stringResource(R.string.category_place), stringResource(R.string.category_place_note)) {
    row {
      SwitchRow(stringResource(R.string.own_place), place != null, stringResource(R.string.own_place_detail)) { on ->
        edit { copy(place = if (on) app.settings.downloadLocation.categoryPlace() else null) }
      }
    }
    if (place != null) row { PlaceRow(app, place, stringResource(R.string.save_to), server = true) { chosen -> edit { copy(place = chosen.categoryPlace()) } } }
    row {
      SwitchRow(stringResource(R.string.unfinished_folder), category.unfinishedFolder != null, category.unfinishedFolder?.let { Folders.title(context, it) }) { on ->
        if (on) pickUnfinished() else edit { copy(unfinishedFolder = null) }
      }
    }
    if (category.unfinishedFolder != null) row { LinkRow(stringResource(R.string.choose_folder), icon = R.drawable.ic_folder, isEnabled = LocalMayChange.current) { pickUnfinished() } }
  }
}

/** A speed limit in kilobytes per second: buttons for more and less, or the iPhone's slider. Edit Transfers has it too. */
@Composable
internal fun LimitRow(title: String, bytes: Int, change: (Int) -> Unit) {
  val kilobytes = (bytes / 1024).coerceAtLeast(1)
  if (isMaterial) StepperRow(title, kilobytes, 1..1_000_000, 100, stringResource(R.string.kbps_unit)) { change(it * 1024) }
  else SpeedLimitLine(title, kilobytes, 20.dp) { change(it * 1024) }
}

@Composable
private fun LimitsGroup(category: TransferCategory, edit: (TransferCategory.() -> TransferCategory) -> Unit) {
  val down = category.downloadLimit
  val up = category.uploadLimit
  Group(Modifier.readable(), stringResource(R.string.speed_limits)) {
    row { SwitchRow(stringResource(R.string.limit_download), down != null) { on -> edit { copy(downloadLimit = if (on) 1_000 * 1024 else null) } } }
    if (down != null) row { LimitRow(stringResource(R.string.download_limit), down) { edit { copy(downloadLimit = it) } } }
    row { SwitchRow(stringResource(R.string.limit_upload), up != null) { on -> edit { copy(uploadLimit = if (on) 100 * 1024 else null) } } }
    if (up != null) row { LimitRow(stringResource(R.string.upload_limit), up) { edit { copy(uploadLimit = it) } } }
  }
}

/** Its own seeding goals or the usual ones, and what happens once one is reached. */
@Composable
private fun GoalsGroup(app: AppModel, category: TransferCategory, edit: (TransferCategory.() -> TransferCategory) -> Unit) {
  val goals = category.seeding
  // Android has no Trash, so this says what really happens.
  val footer = if (category.whenGoalReached == "removeWithFiles") stringResource(R.string.goal_files_note) else null
  Group(Modifier.readable(), stringResource(R.string.seeding_goals), footer) {
    row {
      ChoiceRow(
        stringResource(R.string.seeding_goals), listOf(false, true), goals != null, { stringResource(if (it) R.string.its_own else R.string.usual) },
        detail = if (goals != null && goals.ratio == null && goals.minutes == null) stringResource(R.string.shares_forever) else null,
      ) { isOwn ->
        val general = app.settings.values
        edit {
          copy(seeding = if (!isOwn) null else seeding ?: SeedingGoals(
            general.ratioLimit.takeIf { general.ratioLimitEnabled } ?: 2.0, general.seedTimeLimitMinutes.takeIf { general.seedTimeLimitEnabled }))
        }
      }
    }
    if (goals != null) {
      row { SwitchRow(stringResource(R.string.stop_at_ratio), goals.ratio != null) { on -> edit { copy(seeding = goals.copy(ratio = if (on) 2.0 else null)) } } }
      goals.ratio?.let { ratio -> row { RatioRow(ratio) { edit { copy(seeding = goals.copy(ratio = it)) } } } }
      row { SwitchRow(stringResource(R.string.stop_after_time), goals.minutes != null) { on -> edit { copy(seeding = goals.copy(minutes = if (on) 24 * 60 else null)) } } }
      goals.minutes?.let { minutes ->
        row {
          val hours = (minutes / 60).coerceAtLeast(1)
          StepperRow(stringResource(R.string.seeding_time), hours, 1..720, detail = pluralStringResource(R.plurals.hours_count, hours, hours)) {
            edit { copy(seeding = goals.copy(minutes = it * 60)) }
          }
        }
      }
    }
    row {
      ChoiceRow(stringResource(R.string.when_goal), goalActions, category.whenGoalReached, { stringResource(goalName(it)) }) { action -> edit { copy(whenGoalReached = action) } }
    }
  }
}

private fun goalName(action: String) = when (action) {
  "remove" -> R.string.goal_remove
  "removeWithFiles" -> R.string.goal_remove_files
  else -> R.string.goal_stop
}

/** How what's put into it is added: its priority, whether it starts, in order, and how many run at once. */
@Composable
private fun AddingGroup(app: AppModel, category: TransferCategory, edit: (TransferCategory.() -> TransferCategory) -> Unit) {
  val queue = category.queue
  val hasQueue = queue.maxActiveDownloads != null || queue.maxActiveSeeds != null
  Group(Modifier.readable(), stringResource(R.string.when_added), if (hasQueue) stringResource(R.string.queue_own_note) else null) {
    row {
      ChoiceRow(
        stringResource(R.string.priority), listOf<Int?>(null) + TransferPriority.entries.map { it.raw }, category.priority,
        { raw -> if (raw == null) stringResource(R.string.usual) else stringResource(TransferPriority.of(raw).title) },
      ) { raw -> edit { copy(priority = raw) } }
    }
    row {
      ChoiceRow(
        stringResource(R.string.start_title), listOf<Boolean?>(null, false, true), category.startsPaused,
        { paused -> stringResource(if (paused == null) R.string.usual else if (paused) R.string.add_paused else R.string.start_at_once) },
      ) { paused -> edit { copy(startsPaused = paused) } }
    }
    row { SwitchRow(stringResource(R.string.sequential), category.sequential == true) { on -> edit { copy(sequential = if (on) true else null) } } }
    row {
      SwitchRow(stringResource(R.string.queue_own), hasQueue) { on ->
        val general = app.settings.values
        edit { copy(queue = if (on) CategoryQueueRules((general.maxActiveDownloads / 2).coerceAtLeast(1), general.maxActiveSeeds) else CategoryQueueRules()) }
      }
    }
    if (hasQueue) {
      row { StepperRow(stringResource(R.string.active_downloads), queue.maxActiveDownloads ?: 1, 1..50) { edit { copy(queue = queue.copy(maxActiveDownloads = it)) } } }
      row { StepperRow(stringResource(R.string.active_seeds), queue.maxActiveSeeds ?: 1, 1..100) { edit { copy(queue = queue.copy(maxActiveSeeds = it)) } } }
    }
  }
}

/** The pattern finished transfers are named by, with its parts to touch and what it makes of some transfers. */
@Composable
private fun NamingGroup(app: AppModel, category: TransferCategory, edit: (TransferCategory.() -> TransferCategory) -> Unit) {
  val transfers by app.transfers.state.collectAsStateWithLifecycle()
  val haptics = LocalHaptics.current
  val pattern = category.naming.orEmpty()
  // Its own transfers first, so that what's shown is what will happen.
  val sample = (transfers.torrents.filter { it.category == category.id } + transfers.torrents).distinctBy { it.id }.take(3)
  var names by remember { mutableStateOf<List<Pair<String, String>>>(emptyList()) }
  LaunchedEffect(pattern, sample.map { it.id }) {
    if (pattern.isBlank() || sample.isEmpty()) {
      names = emptyList()
      return@LaunchedEffect
    }
    delay(300)
    val made = runCatching { app.swirl.categories.previewName(pattern, sample.map { it.id }, category.id) }.getOrNull() ?: return@LaunchedEffect
    names = sample.mapNotNull { torrent -> made[torrent.id]?.let { torrent.name to it } }
  }
  Group(Modifier.readable(), stringResource(R.string.naming_title), stringResource(R.string.naming_note)) {
    row { FieldRow(stringResource(R.string.naming_pattern), pattern, { edit { copy(naming = it.ifEmpty { null }) } }, "{name} ({year})", isCode = true) }
    row {
      FlowRow(Modifier.fillMaxWidth().padding(horizontal = if (isMaterial) 16.dp else 20.dp, vertical = 8.dp), Arrangement.spacedBy(8.dp), Arrangement.spacedBy(4.dp)) {
        namingParts.forEach { part ->
          FilterChip(false, {
            haptics.select()
            edit { copy(naming = (naming.orEmpty() + "{$part}")) }
          }, { Text("{$part}", style = MaterialTheme.typography.labelLarge) }, enabled = LocalMayChange.current, isOnCard = true)
        }
      }
    }
    names.forEach { (before, after) ->
      row { Row(after, detail = before, icon = R.drawable.ic_rename) }
    }
  }
}

/** What happens once a transfer is finished: unpacking, a copy in the cloud, a notification and Tasker's broadcast. */
@Composable
private fun EndGroup(app: AppModel, category: TransferCategory, edit: (TransferCategory.() -> TransferCategory) -> Unit) {
  val context = LocalContext.current
  val cloud by app.swirl.cloud.state.collectAsStateWithLifecycle()
  val actions = category.afterwards
  var browsing by remember { mutableStateOf<CloudAccount?>(null) }
  fun change(new: AfterwardsActions) = edit { copy(afterwards = new) }
  val pickUnpack = rememberFolderPicker(app, server = true) { path -> if (path != null) change(actions.copy(unpack = UnpackPlace(folder = path))) }
  val unpack = when {
    actions.unpack == null -> "off"
    actions.unpack.folder != null -> "folder"
    else -> "beside"
  }
  val copy = actions.copyToCloud?.let(CloudLocation::parse)
  Column(Modifier.readable()) {
    Group(title = stringResource(R.string.afterwards), footer = stringResource(R.string.unpack_note)) {
      row {
        ChoiceRow(stringResource(R.string.unpack), listOf("off", "beside", "folder"), unpack, { stringResource(unpackName(it)) }, detail = actions.unpack?.folder?.let { Folders.title(context, it) }) { kind ->
          when (kind) {
            "off" -> change(actions.copy(unpack = null))
            "beside" -> change(actions.copy(unpack = UnpackPlace(beside = true)))
            else -> pickUnpack()
          }
        }
      }
      row {
        ChoiceRow(
          stringResource(R.string.copy_to_cloud), listOf<String?>(null) + cloud.usable.map { it.id }, copy?.account,
          { account ->
            when {
              account == null -> stringResource(R.string.off)
              copy != null && account == copy.account -> placeName(app, SaveLocation.Cloud(copy))
              else -> (cloud.accounts.firstOrNull { it.id == account }?.name ?: stringResource(R.string.removed_connection)) + "…"
            }
          }, isEnabled = cloud.usable.isNotEmpty() || copy != null,
        ) { account ->
          if (account == null) change(actions.copy(copyToCloud = null)) else browsing = cloud.accounts.firstOrNull { it.id == account }
        }
      }
      row { SwitchRow(stringResource(R.string.notify_me), actions.notifies) { on -> change(actions.copy(notifies = on)) } }
      row { FieldRow(stringResource(R.string.automation_name), actions.automation.orEmpty(), { change(actions.copy(automation = it.ifBlank { null })) }, stringResource(R.string.automation_hint)) }
    }
    Footer(stringResource(R.string.automation_note))
  }
  browsing?.let { account ->
    CloudFolderSheet(app, account, copy?.takeIf { it.account == account.id }?.path.orEmpty(), { browsing = null }, stringResource(R.string.copy_here)) { path ->
      browsing = null
      change(actions.copy(copyToCloud = CloudLocation(account.id, path).text))
    }
  }
}

private fun unpackName(kind: String) = when (kind) {
  "beside" -> R.string.unpack_beside
  "folder" -> R.string.unpack_folder
  else -> R.string.off
}
