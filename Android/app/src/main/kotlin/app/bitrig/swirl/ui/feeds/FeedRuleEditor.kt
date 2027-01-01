package app.bitrig.swirl.ui.feeds

import androidx.activity.compose.BackHandler
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.selection.toggleable
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material3.Icon
import androidx.compose.material3.LocalTextStyle
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.res.pluralStringResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.state.ToggleableState
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import app.bitrig.swirl.R
import app.bitrig.swirl.engine.FeedAction
import app.bitrig.swirl.engine.FeedPlace
import app.bitrig.swirl.engine.FeedPreviewEntry
import app.bitrig.swirl.engine.FeedRule
import app.bitrig.swirl.engine.TransferPriority
import app.bitrig.swirl.feel.LocalHaptics
import app.bitrig.swirl.store.SaveLocation
import app.bitrig.swirl.system.Format
import app.bitrig.swirl.ui.AppModel
import app.bitrig.swirl.ui.add.MainButton
import app.bitrig.swirl.ui.add.MenuItem
import app.bitrig.swirl.ui.add.Note
import app.bitrig.swirl.ui.add.PlaceRow
import app.bitrig.swirl.ui.add.PlainField
import app.bitrig.swirl.ui.add.codeStyle
import app.bitrig.swirl.ui.categories.SizeUnit
import app.bitrig.swirl.ui.categories.categoriesOf
import app.bitrig.swirl.ui.detail.SpeedLimitLine
import app.bitrig.swirl.ui.parts.AlertDialog
import app.bitrig.swirl.ui.parts.ChoiceRow
import app.bitrig.swirl.ui.parts.DropdownMenu
import app.bitrig.swirl.ui.parts.FilledIconButton
import app.bitrig.swirl.ui.parts.Group
import app.bitrig.swirl.ui.parts.GroupScope
import app.bitrig.swirl.ui.parts.LinkRow
import app.bitrig.swirl.ui.parts.ListPage
import app.bitrig.swirl.ui.parts.LoadingIndicator
import app.bitrig.swirl.ui.parts.LocalMayChange
import app.bitrig.swirl.ui.parts.OutlinedTextField
import app.bitrig.swirl.ui.parts.Row
import app.bitrig.swirl.ui.parts.Skeleton
import app.bitrig.swirl.ui.parts.StepperRow
import app.bitrig.swirl.ui.parts.SwitchRow
import app.bitrig.swirl.ui.parts.TextButton
import app.bitrig.swirl.ui.parts.TriStateCheckbox
import app.bitrig.swirl.ui.parts.hasLargeText
import app.bitrig.swirl.ui.parts.readable
import app.bitrig.swirl.ui.parts.title
import app.bitrig.swirl.ui.settings.Segments
import app.bitrig.swirl.ui.theme.LocalStatusColors
import app.bitrig.swirl.ui.theme.isMaterial
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch

/**
 * One feed rule on a page of its own: what it reads, what it asks of a title, the series it follows, what happens with what it takes, and,
 * while it's edited, what it would do with every item its feeds have now, and why. It's saved with the button at the top, since the preview
 * shows what it would do before it does anything.
 * @param route [id], ["new"], ["new", feed], ["item", feed, item] or ["copy", id].
 */
@Composable
fun FeedRuleEditor(app: AppModel, route: List<String>, back: () -> Unit) {
  val state by app.swirl.feedRules.state.collectAsStateWithLifecycle()
  val feeds by app.swirl.feeds.state.collectAsStateWithLifecycle()
  val kind = route.firstOrNull().orEmpty()
  val saved = state.rules.firstOrNull { it.id == kind }
  val source: FeedRule? = when (kind) {
    "new" -> FeedRule(feeds = listOfNotNull(route.getOrNull(1)))
    "item" -> {
      val feed = route.getOrNull(1).orEmpty()
      // An item's ID is often an address or a title, with slashes of its own.
      val item = route.drop(2).joinToString("/")
      feeds.items[feed]?.firstOrNull { it.id == item }?.let { ruleFrom(it.title, feed) } ?: FeedRule(feeds = listOf(feed))
    }
    "copy" -> state.rules.firstOrNull { it.id == route.getOrNull(1) }?.let(::duplicateOf)
    else -> saved
  }
  if (source == null) {
    // The rules come a moment after the app starts. One that's gone for good closes its page.
    LaunchedEffect(Unit) {
      delay(5_000)
      back()
    }
    return ListPage(stringResource(R.string.rule), back) { item { Skeleton(Modifier.readable(), 4) } }
  }
  Editor(app, route.joinToString("/"), source, saved.takeIf { kind != "copy" && kind != "new" && kind != "item" }, back)
}

@Composable
private fun Editor(app: AppModel, key: String, source: FeedRule, saved: FeedRule?, back: () -> Unit) {
  val store = app.swirl.feedRules
  val state by store.state.collectAsStateWithLifecycle()
  val feeds by app.swirl.feeds.state.collectAsStateWithLifecycle()
  val haptics = LocalHaptics.current
  val scope = rememberCoroutineScope()
  val first = remember(key) { RuleDraft.of(source) }
  var draft by remember(key) { mutableStateOf(first) }
  var problem by remember { mutableStateOf<String?>(null) }
  var isSaving by remember { mutableStateOf(false) }
  var isLeaving by remember { mutableStateOf(false) }
  var isRemoving by remember { mutableStateOf(false) }
  var isResetting by remember { mutableStateOf(false) }
  val isNew = saved == null
  val rights = feedRights(app)
  val lookOnly = lookOnlyFeedWords(app, rights)

  // Patterns are checked by the engine while they're typed, a moment after the last change.
  var patternProblems by remember { mutableStateOf(emptyMap<Long, String>()) }
  val patterns = draft.conditions.filter { isPattern(it.type) && it.text.isNotBlank() }.map { it.key to it.text.trim() }
  LaunchedEffect(patterns) {
    delay(250)
    patternProblems = patterns.mapNotNull { (key, text) ->
      try {
        store.checkPattern(text)?.let { key to it }
      } catch (e: CancellationException) {
        throw e
      } catch (e: Exception) {
        null
      }
    }.toMap()
  }
  val blocker = draft.blocker(patternProblems)
  val current = draft.current

  // What it would do with the items there are, with what isn't saved yet.
  var preview by remember { mutableStateOf<List<FeedPreviewEntry>?>(null) }
  val itemCount = feeds.items.values.sumOf { it.size }
  LaunchedEffect(current, itemCount, blocker == null) {
    problem = null
    if (blocker != null) return@LaunchedEffect
    delay(300)
    preview = try {
      store.preview(current)
    } catch (e: CancellationException) {
      throw e
    } catch (e: Exception) {
      problem = e.localizedMessage
      emptyList()
    }
  }
  val downloads = preview?.count { it.decision == "download" } ?: 0

  val hasEdits = draft != first
  fun leave() {
    if (hasEdits) isLeaving = true else back()
  }
  BackHandler(hasEdits, ::leave)
  fun save(applyNow: Boolean) {
    if (isSaving || blocker != null || !rights.changes) return
    isSaving = true
    scope.launch {
      try {
        store.save(current, applyNow)
        haptics.success()
        back()
      } catch (e: CancellationException) {
        throw e
      } catch (e: Exception) {
        haptics.failure()
        problem = e.localizedMessage ?: e.toString()
      } finally {
        isSaving = false
      }
    }
  }

  FeedListPage(
    current.name.ifBlank { null } ?: suggestedName(current) ?: stringResource(if (isNew) R.string.new_rule else R.string.rule), ::leave, rights,
    actions = { FilledIconButton({ save(false) }, enabled = rights.changes && blocker == null && !isSaving && (isNew || hasEdits)) { Icon(painterResource(R.drawable.ic_check), stringResource(R.string.save)) } },
  ) {
    lookOnlyFeedNote(lookOnly, Modifier.readable())
    problem?.let { text -> item("problem") { Note(text, Modifier.readable(), isProblem = true) } }
    item("general") { GeneralGroup(app, draft, blocker) { draft = it } }
    item("conditions") { ConditionsGroup(draft, patternProblems) { draft = it } }
    item("series") {
      SeriesGroup(draft, saved != null) { change ->
        if (change == null) isResetting = true else draft = change
      }
    }
    item("action") { ActionGroup(app, draft) { draft = it } }
    // What it would take can be looked through also where the rule can't be changed.
    item("preview") { CompositionLocalProvider(LocalMayChange provides true) { PreviewGroup(app, preview.takeIf { blocker == null }, blocker != null, feeds.feeds.isEmpty()) } }
    if (rights.changes && current.isEnabled && downloads > 0) item("apply") {
      Box(Modifier.readable()) {
        MainButton(stringResource(R.string.feedrule_save_download), R.drawable.ic_download, blocker == null && !isSaving, R.drawable.ic_arrow_down) { save(true) }
      }
    }
    if (saved != null && rights.changes) item("remove") {
      Group(Modifier.readable()) {
        row { LinkRow(stringResource(R.string.feedrule_remove_dots), icon = R.drawable.ic_delete, iconColor = MaterialTheme.colorScheme.error) { isRemoving = true } }
      }
    }
    // The newest of what it downloaded, as the history has it.
    val taken = if (saved == null) emptyList() else state.history.filter { it.rule == saved.id }.take(5)
    if (taken.isNotEmpty()) item("taken") {
      Group(Modifier.readable(), stringResource(R.string.feeds_history)) {
        taken.forEach { entry -> row { Row(entry.title, detail = listOfNotNull(Format.moment(entry.date), entry.episode).joinToString(" · "), icon = R.drawable.ic_check_circle) } }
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
  if (isRemoving) RemoveRuleDialog({ isRemoving = false }) {
    isRemoving = false
    saved?.let { store.remove(it.id) }
    back()
  }
  if (isResetting) ResetEpisodesDialog({ isResetting = false }) {
    isResetting = false
    saved?.let { store.resetEpisodes(it.id) }
    haptics.success()
  }
}

// What it reads

@Composable
private fun GeneralGroup(app: AppModel, draft: RuleDraft, blocker: RuleBlocker?, change: (RuleDraft) -> Unit) {
  val feeds by app.swirl.feeds.state.collectAsStateWithLifecycle()
  val haptics = LocalHaptics.current
  val removed = draft.rule.feeds.count { id -> feeds.feeds.none { it.id == id } }
  val footer = when {
    blocker == RuleBlocker.NoFeed -> stringResource(R.string.feedrule_choose_feed)
    draft.readsAll -> stringResource(R.string.feedrule_reads_all)
    removed > 0 -> stringResource(R.string.feedrule_removed_feeds, removed)
    else -> null
  }
  Group(Modifier.readable(), footer = footer) {
    row {
      TextRow(stringResource(R.string.name), draft.rule.name, { change(draft.copy(rule = draft.rule.copy(name = it.take(FeedRuleLimits.NAME)))) }, suggestedName(draft.current).orEmpty())
    }
    row { SwitchRow(stringResource(R.string.rule_enabled), draft.rule.isEnabled) { change(draft.copy(rule = draft.rule.copy(isEnabled = it))) } }
    row {
      ChoiceRow(stringResource(R.string.feeds), listOf(true, false), draft.readsAll, { stringResource(if (it) R.string.all_feeds else R.string.feedrule_only_chosen) }, icon = R.drawable.ic_rss) {
        change(draft.copy(readsAll = it))
      }
    }
    if (!draft.readsAll) feeds.feeds.forEach { feed ->
      row {
        val isOn = feed.id in draft.rule.feeds
        Row(
          feed.title.ifBlank { feed.url },
          Modifier.toggleable(isOn, LocalMayChange.current, Role.Checkbox) { on ->
            haptics.switched(on)
            change(draft.reads(feed.id, on))
          },
        ) { TriStateCheckbox(if (isOn) ToggleableState.On else ToggleableState.Off, null) }
      }
    }
  }
}

// What it asks

@Composable
private fun ConditionsGroup(draft: RuleDraft, patternProblems: Map<Long, String>, change: (RuleDraft) -> Unit) {
  val notes = listOfNotNull(
    when {
      draft.conditions.isEmpty() && draft.followsSeries -> stringResource(R.string.feedrule_no_conditions_series)
      draft.conditions.isEmpty() -> stringResource(R.string.feedrule_no_conditions)
      else -> stringResource(R.string.feedrule_all_fit)
    },
    stringResource(R.string.feedrule_words_note),
    stringResource(R.string.feedrule_pattern_note).takeIf { draft.conditions.any { isPattern(it.type) } },
  )
  fun set(index: Int, condition: ConditionDraft) = change(draft.copy(conditions = draft.conditions.mapIndexed { at, it -> if (at == index) condition else it }))
  Column(Modifier.readable(), Arrangement.spacedBy(12.dp)) {
    draft.conditions.forEachIndexed { index, condition ->
      Group(title = if (index == 0) stringResource(R.string.conditions) else null) {
        row {
          ChoiceRow(stringResource(R.string.feedrule_condition), conditionTypes, condition.type, { conditionName(it) }) { set(index, condition.copy(type = it)) }
        }
        conditionRows(condition, patternProblems[condition.key]) { set(index, it) }
        row {
          LinkRow(stringResource(R.string.remove_condition), icon = R.drawable.ic_remove, isEnabled = LocalMayChange.current) { change(draft.copy(conditions = draft.conditions.filterIndexed { at, _ -> at != index })) }
        }
      }
    }
    var isChoosing by remember { mutableStateOf(false) }
    Group(title = if (draft.conditions.isEmpty()) stringResource(R.string.conditions) else null, footer = notes.joinToString("\n\n")) {
      row {
        Box {
          LinkRow(stringResource(R.string.add_condition), icon = R.drawable.ic_add, isEnabled = LocalMayChange.current && draft.conditions.size < FeedRuleLimits.CONDITIONS) { isChoosing = true }
          Box(Modifier.align(Alignment.BottomEnd)) {
            DropdownMenu(isChoosing, { isChoosing = false }) {
              conditionTypes.forEach { type ->
                MenuItem(null, conditionName(type)) {
                  isChoosing = false
                  change(draft.copy(conditions = draft.conditions + ConditionDraft(RuleDraft.nextKey(), type)))
                }
              }
            }
          }
        }
      }
    }
  }
}

/** What a condition of its kind is set by. */
private fun GroupScope.conditionRows(condition: ConditionDraft, problem: String?, change: (ConditionDraft) -> Unit) {
  when (condition.type) {
    "size" -> {
      row {
        ChoiceRow(stringResource(R.string.size_unit), SizeUnit.entries, condition.unit, { stringResource(if (it == SizeUnit.MB) R.string.unit_mb else R.string.unit_gb) }) {
          change(condition.copy(unit = it))
        }
      }
      val number = KeyboardOptions(keyboardType = KeyboardType.Decimal, imeAction = ImeAction.Done)
      row { TextRow(stringResource(R.string.size_at_least), condition.least, { change(condition.copy(least = it.take(12))) }, "1", number, isError = condition.isContradictory) }
      row { TextRow(stringResource(R.string.size_at_most), condition.most, { change(condition.copy(most = it.take(12))) }, "50", number, isError = condition.isContradictory) }
    }
    "age" -> row {
      ChoiceRow(stringResource(R.string.feedrule_not_older), withValue(ageChoices, condition.age), condition.age, { durationWords(it.toDouble()) }) { change(condition.copy(age = it)) }
    }
    "seeds" -> row { StepperRow(stringResource(R.string.size_at_least), condition.seeds, 0..1_000_000) { change(condition.copy(seeds = it)) } }
    else -> {
      val pattern = isPattern(condition.type)
      row {
        TextRow(
          stringResource(
            when {
              pattern -> R.string.naming_pattern
              condition.type == "category" -> R.string.feedrule_feed_category
              else -> R.string.feedrule_words
            }),
          condition.text, { change(condition.copy(text = it.take(FeedRuleLimits.TEXT))) },
          when {
            pattern -> """S\d{2}E\d{2}"""
            condition.type == "category" -> stringResource(R.string.feedrule_category_hint)
            condition.type == "containsAny" -> "2160p, 4K"
            condition.type == "containsNone" -> "cam, sample"
            else -> "ubuntu lts"
          },
          KeyboardOptions(autoCorrectEnabled = !pattern, imeAction = ImeAction.Done), isCode = pattern, isError = problem != null || condition.text.isBlank())
      }
      if (problem != null) row { Note(problem, Modifier.padding(vertical = 12.dp), isProblem = true) }
    }
  }
}

// The series

/** @param change Gets null for resetting the episodes it took. */
@Composable
private fun SeriesGroup(draft: RuleDraft, isSaved: Boolean, change: (RuleDraft?) -> Unit) {
  val series = draft.series
  fun set(new: SeriesDraft) = change(draft.copy(series = new))
  val any = stringResource(R.string.feedrule_any)
  val footer = if (!draft.followsSeries) null else listOfNotNull(
    stringResource(R.string.feedrule_series_note),
    if (!series.hasQuality) null else stringResource(if (series.wait > 0) R.string.feedrule_wait_note else R.string.feedrule_first_note),
    stringResource(R.string.feedrule_start_note),
  ).joinToString("\n\n")
  Group(Modifier.readable(), stringResource(R.string.feedrule_series), footer) {
    row { SwitchRow(stringResource(R.string.feedrule_follow), draft.followsSeries, icon = R.drawable.ic_movie) { change(draft.copy(followsSeries = it)) } }
    if (!draft.followsSeries) return@Group
    row { TextRow(stringResource(R.string.feedrule_series), series.title, { set(series.copy(title = it.take(FeedRuleLimits.NAME))) }, stringResource(R.string.feedrule_any_series)) }
    row {
      TextRow(
        stringResource(R.string.feedrule_from_episode_field), series.start, { set(series.copy(start = it.take(40))) }, "S03E01",
        KeyboardOptions(autoCorrectEnabled = false, keyboardType = KeyboardType.Ascii, imeAction = ImeAction.Done), isError = series.hasStartProblem)
    }
    if (series.hasStartProblem) row { Note(stringResource(R.string.feedrule_start_problem), Modifier.padding(vertical = 12.dp), isProblem = true) }
    row {
      ChoiceRow(stringResource(R.string.feedrule_resolution), listOf<Int?>(null) + resolutionChoices, series.resolution, { it?.let { p -> "${p}p" } ?: any }) { set(series.copy(resolution = it)) }
    }
    row {
      ChoiceRow(stringResource(R.string.feedrule_source), listOf<String?>(null) + sourceChoices.map { it.first }, series.source, { id -> sourceChoices.firstOrNull { it.first == id }?.second ?: any }) {
        set(series.copy(source = it))
      }
    }
    row {
      ChoiceRow(stringResource(R.string.feedrule_codec), listOf<String?>(null) + codecChoices.map { it.first }, series.codec, { id -> codecChoices.firstOrNull { it.first == id }?.second ?: any }) {
        set(series.copy(codec = it))
      }
    }
    if (series.hasQuality) row {
      val notAtAll = stringResource(R.string.feedrule_not_at_all)
      ChoiceRow(stringResource(R.string.feedrule_waits_for_it), listOf(0.0) + withValue(waitChoices, series.wait.takeIf { it > 0 }), series.wait, { if (it <= 0) notAtAll else durationWords(it) }) {
        set(series.copy(wait = it))
      }
    }
    row { SwitchRow(stringResource(R.string.feedrule_avoid_poor), series.avoidsPoorCopies) { set(series.copy(avoidsPoorCopies = it)) } }
    row { SwitchRow(stringResource(R.string.feedrule_corrections), series.takesCorrections) { set(series.copy(takesCorrections = it)) } }
    row { SwitchRow(stringResource(R.string.feedrule_season_packs), series.takesSeasonPacks) { set(series.copy(takesSeasonPacks = it)) } }
    if (isSaved) row { LinkRow(stringResource(R.string.feedrule_reset_dots), icon = R.drawable.ic_refresh, isEnabled = LocalMayChange.current) { change(null) } }
  }
}

// What happens

@Composable
private fun ActionGroup(app: AppModel, draft: RuleDraft, change: (RuleDraft) -> Unit) {
  val categories = categoriesOf(app)
  val action = draft.rule.action
  fun set(new: FeedAction) = change(draft.copy(rule = draft.rule.copy(action = new)))
  val removed = stringResource(R.string.removed_category)
  val ids = listOf<String?>(null) + categories.map { it.id } + listOfNotNull(action.category?.takeIf { id -> categories.none { it.id == id } })
  Group(Modifier.readable(), stringResource(R.string.feedrule_what_happens), stringResource(R.string.feedrule_action_note)) {
    row {
      ChoiceRow(stringResource(R.string.watch_category), ids, action.category, { id ->
        if (id == null) stringResource(R.string.chosen_by_rules) else categories.firstOrNull { it.id == id }?.name?.ifBlank { null } ?: removed
      }, icon = R.drawable.ic_label) { set(action.copy(category = it)) }
    }
    row {
      SwitchRow(stringResource(R.string.feedrule_own_place), draft.hasPlace, icon = R.drawable.ic_folder) { on ->
        change(draft.copy(hasPlace = on, place = draft.place ?: placeOf(app.settings.downloadLocation)))
      }
    }
    if (draft.hasPlace) row {
      PlaceRow(app, draft.place?.location() ?: app.settings.downloadLocation, server = true) { change(draft.copy(place = placeOf(it))) }
    }
    row { SwitchRow(stringResource(R.string.feedrule_add_paused), action.startsPaused, icon = R.drawable.ic_pause_circle) { set(action.copy(startsPaused = it)) } }
    row {
      ChoiceRow(stringResource(R.string.priority), TransferPriority.entries, TransferPriority.of(action.priority ?: TransferPriority.normal.raw), { stringResource(it.title) }, icon = R.drawable.ic_sort) {
        set(action.copy(priority = it.raw.takeIf { _ -> it != TransferPriority.normal }))
      }
    }
    row { SwitchRow(stringResource(R.string.limit_download_speed), draft.limitsDownload, icon = R.drawable.ic_arrow_circle_down) { change(draft.copy(limitsDownload = it)) } }
    if (draft.limitsDownload) row { SpeedRow(stringResource(R.string.download), draft.downloadKB, 100) { change(draft.copy(downloadKB = it)) } }
    row { SwitchRow(stringResource(R.string.limit_upload_speed), draft.limitsUpload, icon = R.drawable.ic_arrow_circle_up) { change(draft.copy(limitsUpload = it)) } }
    if (draft.limitsUpload) row { SpeedRow(stringResource(R.string.upload), draft.uploadKB, 50) { change(draft.copy(uploadKB = it)) } }
    row { LabelsRow(action.labels) { set(action.copy(labels = it)) } }
  }
}

/** A speed limit in KB/s: with buttons for more and less, or with the iPhone's slider, as on the Bandwidth page. */
@Composable
private fun SpeedRow(title: String, value: Int, step: Int, change: (Int) -> Unit) =
  if (isMaterial) StepperRow(title, value, 1..1_000_000, step, stringResource(R.string.kbps_unit), change = change) else SpeedLimitLine(title, value, 20.dp, change)

/** Labels typed with commas between them, kept as the list the engine has. */
@Composable
private fun LabelsRow(labels: List<String>, change: (List<String>) -> Unit) {
  var text by remember { mutableStateOf(labels.joinToString(", ")) }
  // A change from elsewhere comes in, but not what's only being typed.
  LaunchedEffect(labels) { if (labelsOf(text) != labels) text = labels.joinToString(", ") }
  TextRow(stringResource(R.string.labels), text, {
    text = it.take(400)
    val parsed = labelsOf(text)
    if (parsed != labels) change(parsed)
  }, stringResource(R.string.feedrule_labels_hint))
}

private fun placeOf(location: SaveLocation) = when (location) {
  is SaveLocation.Folder -> FeedPlace(folder = location.path)
  is SaveLocation.Cloud -> FeedPlace(cloud = location.location)
}

private fun FeedPlace.location(): SaveLocation? = cloud?.let { SaveLocation.Cloud(it) } ?: folder?.let { SaveLocation.Folder(it) }

// The preview

/**
 * What the rule would do with every item of its feeds now.
 * @param entries Null while it's being worked out.
 */
@Composable
private fun PreviewGroup(app: AppModel, entries: List<FeedPreviewEntry>?, isBlocked: Boolean, hasNoFeeds: Boolean) {
  val rules by app.swirl.feedRules.state.collectAsStateWithLifecycle()
  var showsAll by remember { mutableStateOf(false) }
  val shown = entries?.let { shownPreview(it, showsAll) }.orEmpty()
  Group(Modifier.readable(), stringResource(R.string.feedrule_preview_title), stringResource(R.string.feedrule_preview_note)) {
    when {
      isBlocked -> row { Row(stringResource(R.string.feedrule_preview_blocked), icon = R.drawable.ic_info) }
      entries == null -> row { Row(stringResource(R.string.feedrule_preview_loading), start = { LoadingIndicator(Modifier.size(24.dp)) }) }
      entries.isEmpty() -> row { Row(stringResource(if (hasNoFeeds) R.string.feedrule_preview_no_feeds else R.string.feedrule_preview_no_items), icon = R.drawable.ic_info) }
      else -> {
        val waits = entries.count { it.decision == "wait" }
        row {
          Row(
            stringResource(R.string.feedrule_preview_now, entries.count { it.decision == "download" }, entries.size),
            detail = if (waits > 0) stringResource(R.string.feedrule_waiting_count, waits) else null, icon = R.drawable.ic_filter)
        }
        row {
          Segments(listOf(false, true), showsAll, { stringResource(if (it) R.string.feedrule_preview_all else R.string.feedrule_preview_fitting) },
            Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 8.dp)) { showsAll = it }
        }
        if (shown.isEmpty()) row { Row(stringResource(R.string.feedrule_preview_none)) }
        shown.take(FeedRuleLimits.SHOWN).forEach { entry ->
          row { PreviewRow(entry, entry.otherRule?.let { id -> rules.rules.firstOrNull { it.id == id } }?.let { ruleName(it) }) }
        }
        if (shown.size > FeedRuleLimits.SHOWN) row { Row(pluralStringResource(R.plurals.feedrule_preview_more, shown.size - FeedRuleLimits.SHOWN, shown.size - FeedRuleLimits.SHOWN)) }
      }
    }
  }
}

/** One item of the preview: what the rule would do with it, and every reason. */
@Composable
private fun PreviewRow(entry: FeedPreviewEntry, otherRule: String?) {
  val quiet = MaterialTheme.colorScheme.onSurfaceVariant
  val status = LocalStatusColors.current
  val color = decisionColor(entry.decision)
  Column(
    Modifier.fillMaxWidth().semantics(mergeDescendants = true) {}.padding(horizontal = if (isMaterial) 16.dp else 20.dp, vertical = 10.dp), Arrangement.spacedBy(4.dp),
  ) {
    Row(horizontalArrangement = Arrangement.spacedBy(8.dp), verticalAlignment = Alignment.CenterVertically) {
      Icon(painterResource(decisionIcon(entry.decision)), null, Modifier.size(18.dp), color)
      Text(decisionName(entry.decision), color = color, style = MaterialTheme.typography.labelLarge)
    }
    Text(entry.title, style = MaterialTheme.typography.bodyMedium, maxLines = if (hasLargeText) 6 else 3, overflow = TextOverflow.Ellipsis)
    val details = listOfNotNull(entry.feedTitle.ifBlank { null }, entry.published?.let(Format::ago), entry.episode, entry.quality, otherRule)
    if (details.isNotEmpty()) Text(details.joinToString(" · "), color = quiet, style = MaterialTheme.typography.bodySmall)
    entry.reasons.forEach { reason ->
      Row(horizontalArrangement = Arrangement.spacedBy(6.dp), verticalAlignment = Alignment.Top) {
        Icon(
          painterResource(if (reason.fits) R.drawable.ic_check else R.drawable.ic_close), stringResource(if (reason.fits) R.string.feedrule_fits else R.string.feedrule_decision_no),
          Modifier.padding(top = 1.dp).size(16.dp), if (reason.fits) status.upload else quiet)
        Text(reason.text, color = quiet, style = MaterialTheme.typography.bodySmall)
      }
    }
    entry.waitsUntil?.let { Text(stringResource(R.string.feedrule_waits_until, Format.moment(it)), color = quiet, style = MaterialTheme.typography.bodySmall) }
  }
}

// Fields

/**
 * Text that's typed in a row of a group: Material's field with its name above, or the iPhone's, with its name beside it and the text at the end.
 * It only takes typing where the page may change what it shows (`LocalMayChange`).
 * @param isCode For what's typed exactly, such as patterns.
 */
@Composable
internal fun TextRow(
  title: String, value: String, change: (String) -> Unit, hint: String = "", keyboard: KeyboardOptions = KeyboardOptions(imeAction = ImeAction.Done), isCode: Boolean = false,
  isError: Boolean = false,
) {
  val style = if (isCode) codeStyle else MaterialTheme.typography.bodyLarge
  val mayChange = LocalMayChange.current
  val shade = Modifier.alpha(if (mayChange) 1f else 0.45f)
  if (isMaterial) {
    OutlinedTextField(
      value, change, Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 8.dp), mayChange, textStyle = if (isCode) style else LocalTextStyle.current, label = { Text(title) },
      placeholder = if (hint.isEmpty()) null else { { Text(hint) } }, isError = isError, keyboardOptions = keyboard, singleLine = true, shape = MaterialTheme.shapes.large)
  } else if (hasLargeText) Column(shade.fillMaxWidth().heightIn(min = 54.dp).padding(horizontal = 20.dp, vertical = 8.dp), Arrangement.spacedBy(4.dp)) {
    // Large words need the whole width, so the name is above what's typed.
    Text(title, color = if (isError) MaterialTheme.colorScheme.error else MaterialTheme.colorScheme.onSurface, style = MaterialTheme.typography.bodyLarge)
    PlainField(value, change, title, Modifier.fillMaxWidth(), hint, mayChange, style = style, keyboardOptions = keyboard)
  } else Row(shade.fillMaxWidth().heightIn(min = 54.dp).padding(horizontal = 20.dp, vertical = 8.dp), Arrangement.spacedBy(12.dp), Alignment.CenterVertically) {
    Text(title, color = if (isError) MaterialTheme.colorScheme.error else MaterialTheme.colorScheme.onSurface, style = MaterialTheme.typography.bodyLarge)
    PlainField(value, change, title, Modifier.weight(1f), hint, mayChange, style = style, isAtEnd = true, keyboardOptions = keyboard)
  }
}
