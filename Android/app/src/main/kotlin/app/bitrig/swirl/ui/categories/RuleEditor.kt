package app.bitrig.swirl.ui.categories

import androidx.activity.compose.BackHandler
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import app.bitrig.swirl.R
import app.bitrig.swirl.engine.CategoryCondition
import app.bitrig.swirl.engine.CategoryPreview
import app.bitrig.swirl.engine.CategoryRule
import app.bitrig.swirl.engine.TextMatch
import app.bitrig.swirl.feel.LocalHaptics
import app.bitrig.swirl.ui.AppModel
import app.bitrig.swirl.ui.add.MainButton
import app.bitrig.swirl.ui.parts.AlertDialog
import app.bitrig.swirl.ui.parts.ChoiceRow
import app.bitrig.swirl.ui.parts.FilledIconButton
import app.bitrig.swirl.ui.parts.Group
import app.bitrig.swirl.ui.parts.GroupScope
import app.bitrig.swirl.ui.parts.LinkRow
import app.bitrig.swirl.ui.parts.LoadingIndicator
import app.bitrig.swirl.ui.parts.Row
import app.bitrig.swirl.ui.parts.SwitchRow
import app.bitrig.swirl.ui.parts.TextButton
import app.bitrig.swirl.ui.parts.readable
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.delay
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.booleanOrNull

/** How many of the transfers a rule would take are listed. The number says how many there are. */
private const val LISTED = 30

/**
 * One rule that chooses a category for what's added: settings/rule/<id>, which is new when there's no rule with that ID yet. It's saved
 * with the button at the top, because the preview shows what it would do before it does anything.
 */
@Composable
fun RuleEditor(app: AppModel, id: String, back: () -> Unit) {
  val store = app.swirl.categories
  val state by store.state.collectAsStateWithLifecycle()
  val feeds by app.swirl.feeds.state.collectAsStateWithLifecycle()
  val engineSettings by app.settings.state.collectAsStateWithLifecycle()
  val server by app.swirl.remote.chosen.collectAsStateWithLifecycle()
  // Watched folders are this phone's, also while a server is shown, whose rules can't name them then.
  val folders = if (server == null) engineSettings.watchedFolders.folders.map { it.id to it.name } else emptyList<Pair<String, String>>()
  val noFolders = if (server == null) stringResource(R.string.no_folders_for_rule) else stringResource(R.string.remote_not_here, app.swirl.remote.chosenServer?.name.orEmpty())
  val haptics = LocalHaptics.current
  val settings = state.settings
  val saved = settings.rules.firstOrNull { it.id == id }
  val first = remember(id) { saved ?: CategoryRule(id, category = settings.fallback ?: settings.categories.firstOrNull()?.id.orEmpty(), conditions = listOf(newCondition("name"))) }
  var draft by remember(id) { mutableStateOf(first) }
  // A server's rules only take changes from a device that manages it there; another one is shown as the server has it.
  val mayChange = mayChangeCategories(app)
  LaunchedEffect(saved, mayChange) { if (!mayChange && saved != null) draft = saved }
  // A rule that was new has no category yet when the engine hadn't said which there are.
  LaunchedEffect(settings.categories.isEmpty()) { if (draft.category.isEmpty()) settings.categories.firstOrNull()?.let { draft = draft.copy(category = it.id) } }
  val ids = settings.categories.map { it.id }
  val isChanged = saved == null || draft != saved
  val isComplete = draft.isComplete(ids)
  var isLeaving by remember { mutableStateOf(false) }
  var isDeleting by remember { mutableStateOf(false) }
  fun save() {
    store.save(draft.copy(conditions = draft.conditions.map(::tidied)))
    haptics.success()
    back()
  }
  // Only what was really changed is asked about before it's left behind, and nothing where nothing can be saved.
  val hasEdits = mayChange && isChanged && (saved != null || draft != first)
  fun leave() {
    if (hasEdits) isLeaving = true else back()
  }
  BackHandler(hasEdits, ::leave)
  fun set(index: Int, condition: CategoryCondition) {
    draft = draft.copy(conditions = draft.conditions.mapIndexed { at, it -> if (at == index) condition else it })
  }

  // What it would take of the transfers there are, with what isn't saved yet.
  var preview by remember { mutableStateOf<List<CategoryPreview>?>(null) }
  LaunchedEffect(draft, settings) {
    if (!isComplete) return@LaunchedEffect
    delay(400)
    preview = try {
      store.preview(settings.trying(draft.copy(isEnabled = true, conditions = draft.conditions.map(::tidied))), draft.id)
    } catch (e: CancellationException) {
      throw e
    } catch (e: Exception) {
      emptyList()
    }
  }

  val lookOnly = lookOnlyCategoryWords(app, mayChange)
  CategoryListPage(
    draft.name.ifBlank { stringResource(if (saved == null) R.string.new_rule else R.string.rule) }, ::leave, mayChange,
    actions = { FilledIconButton(::save, enabled = isComplete && isChanged && mayChange) { Icon(painterResource(R.drawable.ic_check), stringResource(R.string.save)) } },
  ) {
    lookOnlyCategoryNote(lookOnly)
    item {
      Group(Modifier.readable()) {
        row { FieldRow(stringResource(R.string.name), draft.name, { draft = draft.copy(name = it) }, ruleTitle(draft)) }
        row { SwitchRow(stringResource(R.string.rule_enabled), draft.isEnabled) { draft = draft.copy(isEnabled = it) } }
        row {
          ChoiceRow(stringResource(R.string.rule_category), ids, draft.category.takeIf { it in ids } ?: ids.firstOrNull().orEmpty(), { categoryName(it) }) {
            draft = draft.copy(category = it)
          }
        }
        row {
          ChoiceRow(stringResource(R.string.rule_needs), listOf(true, false), draft.needsAll, { stringResource(if (it) R.string.needs_all else R.string.needs_any) }) {
            draft = draft.copy(needsAll = it)
          }
        }
      }
    }
    draft.conditions.forEachIndexed { index, condition ->
      item("condition $index") {
        Group(Modifier.readable(), if (index == 0) stringResource(R.string.conditions) else null) {
          row {
            ChoiceRow(stringResource(R.string.condition_type), conditionTypes, condition.type, { stringResource(typeName(it)) }) { type ->
              if (type != condition.type) set(index, newCondition(type))
            }
          }
          conditionRows(condition, feeds.feeds.map { it.id to it.title.ifBlank { it.url } }, folders, noFolders) { set(index, it) }
          if (draft.conditions.size > 1) row {
            LinkRow(stringResource(R.string.remove_condition), icon = R.drawable.ic_remove, isEnabled = mayChange) {
              draft = draft.copy(conditions = draft.conditions.filterIndexed { at, _ -> at != index })
            }
          }
        }
      }
    }
    item {
      Group(Modifier.readable()) {
        row { LinkRow(stringResource(R.string.add_condition), icon = R.drawable.ic_add, isEnabled = mayChange) { draft = draft.copy(conditions = draft.conditions + newCondition("name")) } }
      }
    }
    item { PreviewGroup(app, draft, if (isComplete) preview else emptyList(), isComplete) }
    if (saved != null) item {
      Group(Modifier.readable()) {
        row { LinkRow(stringResource(R.string.delete_rule), icon = R.drawable.ic_delete, iconColor = MaterialTheme.colorScheme.error, isEnabled = mayChange) { isDeleting = true } }
      }
    }
  }

  if (isLeaving) AlertDialog(
    { isLeaving = false },
    confirmButton = {
      TextButton({
        isLeaving = false
        back()
      }) { Text(stringResource(R.string.discard), color = MaterialTheme.colorScheme.error) }
    },
    dismissButton = { TextButton({ isLeaving = false }) { Text(stringResource(R.string.keep_editing)) } },
    title = { Text(stringResource(R.string.discard_title)) })
  if (isDeleting) {
    LaunchedEffect(Unit) { haptics.warning() }
    AlertDialog(
      { isDeleting = false },
      confirmButton = {
        TextButton({
          isDeleting = false
          store.removeRule(id)
          back()
        }) { Text(stringResource(R.string.delete), color = MaterialTheme.colorScheme.error) }
      },
      dismissButton = { TextButton({ isDeleting = false }) { Text(stringResource(R.string.cancel)) } },
      title = { Text(stringResource(R.string.delete_rule_title)) })
  }
}

/** Trackers are kept by their host, and words without the spaces around them. */
private fun tidied(condition: CategoryCondition): CategoryCondition = when (condition.type) {
  "tracker" -> condition.copy(value = JsonPrimitive(trackerValue(condition.text.orEmpty())))
  "name" -> condition.copy(match = condition.match?.let { it.copy(text = it.text.trim()) })
  else -> condition
}

/** What a condition of its kind is set by. */
private fun GroupScope.conditionRows(
  condition: CategoryCondition, feeds: List<Pair<String, String>>, folders: List<Pair<String, String>>, noFolders: String, change: (CategoryCondition) -> Unit,
) {
  when (condition.type) {
    "name" -> {
      val match = condition.match ?: TextMatch()
      row { ChoiceRow(stringResource(R.string.match_kind), textMatches, match.kind, { stringResource(matchName(it)) }) { change(condition.copy(match = match.copy(kind = it))) } }
      row {
        FieldRow(
          stringResource(R.string.match_text), match.text, { change(condition.copy(match = match.copy(text = it))) },
          when (match.kind) {
            "wildcard" -> "*1080p*"
            "containsAnyWord" -> "ubuntu fedora debian"
            else -> "ubuntu"
          }, isCode = match.kind == "wildcard", isError = match.text.isBlank())
      }
    }
    "tracker" -> row {
      FieldRow(
        stringResource(R.string.tracker_address), condition.text.orEmpty(), { change(condition.copy(value = JsonPrimitive(it))) }, "tracker.example.org",
        KeyboardOptions(autoCorrectEnabled = false, keyboardType = KeyboardType.Uri, imeAction = ImeAction.Done), isCode = true, isError = condition.text.isNullOrBlank())
    }
    "size" -> row { SizeRows(condition, change) }
    "kind" -> row {
      ChoiceRow(stringResource(R.string.condition_kind), fileKinds, condition.text?.takeIf { it in fileKinds } ?: "video", { stringResource(kindName(it)) }) {
        change(condition.copy(value = JsonPrimitive(it)))
      }
    }
    "private" -> row {
      val isPrivate = (condition.value as? JsonPrimitive)?.booleanOrNull ?: true
      ChoiceRow(stringResource(R.string.condition_private), listOf(true, false), isPrivate, { stringResource(if (it) R.string.private_word else R.string.public_word) }) {
        change(condition.copy(value = JsonPrimitive(it)))
      }
    }
    "feed" -> row { SourceRow(stringResource(R.string.condition_feed), feeds, condition, stringResource(R.string.no_feeds_for_rule), change) }
    else -> row { SourceRow(stringResource(R.string.condition_folder), folders, condition, noFolders, change) }
  }
}

/** A feed or a watched folder, of the ones there are. */
@Composable
private fun SourceRow(title: String, sources: List<Pair<String, String>>, condition: CategoryCondition, none: String, change: (CategoryCondition) -> Unit) {
  val chosen = condition.text?.takeIf { id -> sources.any { it.first == id } }
  if (sources.isEmpty()) return Row(title, detail = none, isEnabled = false)
  // A condition that asks about nothing yet takes the first one there is.
  LaunchedEffect(chosen == null) { if (chosen == null) change(condition.copy(value = JsonPrimitive(sources.first().first))) }
  ChoiceRow(title, sources.map { it.first }, chosen ?: sources.first().first, { id -> sources.firstOrNull { it.first == id }?.second.orEmpty() }) {
    change(condition.copy(value = JsonPrimitive(it)))
  }
}

/** At least, at most or between two sizes, in megabytes or gigabytes. */
@Composable
private fun SizeRows(condition: CategoryCondition, change: (CategoryCondition) -> Unit) {
  var unit by remember { mutableStateOf(unitFor(condition.atLeast ?: condition.atMost)) }
  var least by remember(unit) { mutableStateOf(amount(condition.atLeast, unit)) }
  var most by remember(unit) { mutableStateOf(amount(condition.atMost, unit)) }
  // A condition from elsewhere comes in, such as the next one once one above it was removed, but not what's only being typed.
  LaunchedEffect(condition.atLeast, condition.atMost) {
    if (bytes(least, unit) != condition.atLeast) least = amount(condition.atLeast, unit)
    if (bytes(most, unit) != condition.atMost) most = amount(condition.atMost, unit)
  }
  val number = KeyboardOptions(keyboardType = KeyboardType.Decimal, imeAction = ImeAction.Done)
  val isWrong = !condition.isComplete()
  Column(Modifier.fillMaxWidth()) {
    ChoiceRow(stringResource(R.string.size_unit), SizeUnit.entries, unit, { stringResource(if (it == SizeUnit.MB) R.string.unit_mb else R.string.unit_gb) }) { unit = it }
    FieldRow(stringResource(R.string.size_at_least), least, {
      least = it
      change(condition.copy(atLeast = bytes(it, unit)))
    }, "1", number, isError = isWrong)
    FieldRow(stringResource(R.string.size_at_most), most, {
      most = it
      change(condition.copy(atMost = bytes(it, unit)))
    }, "50", number, isError = isWrong)
  }
}

/** What the rule would take of the transfers there are, and a way to sort them that way now. */
@Composable
private fun PreviewGroup(app: AppModel, rule: CategoryRule, preview: List<CategoryPreview>?, isComplete: Boolean) {
  val haptics = LocalHaptics.current
  val categories = categoriesOf(app)
  val category = categories.firstOrNull { it.id == rule.category }
  val taken = preview?.filter { it.isByTriedRule }.orEmpty()
  val undecided = preview?.count { it.isUndecided } ?: 0
  val changing = taken.filter { it.changes && it.proposed == rule.category }
  val footer = when {
    !isComplete -> stringResource(R.string.rule_incomplete)
    undecided > 0 -> stringResource(R.string.rule_undecided, undecided)
    else -> null
  }
  Column(Modifier.readable()) {
    Group(title = stringResource(R.string.rule_preview), footer = footer) {
      when {
        !isComplete -> Unit
        preview == null -> row { Row(stringResource(R.string.looking_through), start = { LoadingIndicator() }) }
        taken.isEmpty() -> row { Row(stringResource(R.string.rule_takes_none), icon = R.drawable.ic_info) }
        else -> {
          row { Row(stringResource(R.string.rule_takes, taken.size), icon = R.drawable.ic_filter) }
          taken.take(LISTED).forEach { item ->
            row {
              val now = item.current?.let { id -> categories.firstOrNull { it.id == id }?.name } ?: stringResource(R.string.no_category)
              Row(item.name, detail = if (item.changes) now + " → " + (category?.name ?: "") else now, start = { CategoryDot(category?.colour ?: "plain") })
            }
          }
        }
      }
    }
    if (category != null && changing.isNotEmpty()) {
      Column(Modifier.padding(top = 12.dp)) {
        // Sorting transfers is controlling them, which a server takes from more devices than a change of its rules.
        MainButton(stringResource(R.string.rule_apply, category.name), R.drawable.ic_folder, isEnabled = mayMoveIntoCategories(app), appleIcon = R.drawable.ic_line_folder) {
          haptics.select()
          app.moveToCategory(changing.map { it.id }.toSet(), category)
        }
      }
    }
  }
}
