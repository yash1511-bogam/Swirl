package app.bitrig.swirl.ui.feeds

import androidx.annotation.StringRes
import androidx.compose.foundation.background
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.LazyListScope
import androidx.compose.foundation.lazy.LazyListState
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.draw.clip
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.CustomAccessibilityAction
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.customActions
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import app.bitrig.swirl.R
import app.bitrig.swirl.engine.Feed
import app.bitrig.swirl.engine.FeedHistoryEntry
import app.bitrig.swirl.engine.FeedRule
import app.bitrig.swirl.engine.FeedWaiting
import app.bitrig.swirl.feel.LocalHaptics
import app.bitrig.swirl.feel.ReorderState
import app.bitrig.swirl.feel.dragHandle
import app.bitrig.swirl.feel.rememberReorderState
import app.bitrig.swirl.feel.reorderable
import app.bitrig.swirl.system.Format
import app.bitrig.swirl.ui.AppModel
import app.bitrig.swirl.ui.add.Line
import app.bitrig.swirl.ui.add.MenuItem
import app.bitrig.swirl.ui.add.MenuLine
import app.bitrig.swirl.ui.add.MenuTitle
import app.bitrig.swirl.ui.add.WidePage
import app.bitrig.swirl.ui.add.roomAround
import app.bitrig.swirl.ui.detail.cardPiece
import app.bitrig.swirl.ui.parts.ActionIcon
import app.bitrig.swirl.ui.parts.AlertDialog
import app.bitrig.swirl.ui.parts.Button
import app.bitrig.swirl.ui.parts.Centered
import app.bitrig.swirl.ui.parts.ChoiceRow
import app.bitrig.swirl.ui.parts.DropdownMenu
import app.bitrig.swirl.ui.parts.Empty
import app.bitrig.swirl.ui.parts.Group
import app.bitrig.swirl.ui.parts.LocalFloatingSpace
import app.bitrig.swirl.ui.parts.OutlinedButton
import app.bitrig.swirl.ui.parts.PageFrame
import app.bitrig.swirl.ui.parts.Row
import app.bitrig.swirl.ui.parts.TextButton
import app.bitrig.swirl.ui.parts.Toggle
import app.bitrig.swirl.ui.parts.card
import app.bitrig.swirl.ui.parts.groupShape
import app.bitrig.swirl.ui.parts.hasLargeText
import app.bitrig.swirl.ui.parts.plus
import app.bitrig.swirl.ui.parts.readable
import app.bitrig.swirl.ui.settings.Segments
import app.bitrig.swirl.ui.shell.LocalSides
import app.bitrig.swirl.ui.shell.SidePage
import app.bitrig.swirl.ui.shell.Split
import app.bitrig.swirl.ui.shell.sideTop
import app.bitrig.swirl.ui.theme.LocalStatusColors
import app.bitrig.swirl.ui.theme.isMaterial
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.delay

// The parts of the Feeds page besides the items: the rules in their order, and what they and the person downloaded. Rules are kept
// apart from feeds, so the list is the same whichever feed is chosen; a rule made from the chosen feed reads it.

enum class FeedPart(@param:StringRes val title: Int) { Items(R.string.feeds_items), Rules(R.string.rules), History(R.string.feeds_history) }

private const val RULE = "rule:"

/** Items, rules or history, under the title of the Feeds page. */
@Composable
fun FeedPartPicker(part: FeedPart, modifier: Modifier = Modifier, choose: (FeedPart) -> Unit) =
  Segments(FeedPart.entries, part, { stringResource(it.title) }, modifier.heightIn(min = 48.dp), choose = choose)

/** The page of the rules or the history, in both looks, with the same title and the picker for the parts at the top. */
@Composable
fun FeedPartsPage(app: AppModel, part: FeedPart, choose: (FeedPart) -> Unit) {
  val files = rememberFeedFiles(app)
  val list = rememberLazyListState()
  val second = rememberLazyListState()
  val state by app.swirl.feedRules.state.collectAsStateWithLifecycle()
  var hasMenu by remember { mutableStateOf(false) }
  var isClearing by remember { mutableStateOf(false) }
  var filter by remember { mutableStateOf<HistoryFilter>(HistoryFilter.All) }
  val rights = feedRights(app)
  val lookOnly = lookOnlyFeedWords(app, rights)
  val actions: @Composable androidx.compose.foundation.layout.RowScope.() -> Unit = {
    when (part) {
      FeedPart.Rules -> {
        Box {
          ActionIcon(R.drawable.ic_more, stringResource(R.string.more)) { hasMenu = true }
          FilesMenu(hasMenu, { hasMenu = false }, files, rights.changes)
        }
        ActionIcon(R.drawable.ic_add, stringResource(R.string.new_rule_dots), isEnabled = rights.changes && state.rules.size < FeedRuleLimits.RULES) { app.open("feeds/rule/new") }
      }
      FeedPart.History -> ActionIcon(R.drawable.ic_delete, stringResource(R.string.feeds_clear_history_dots), isEnabled = rights.changes && state.history.isNotEmpty()) { isClearing = true }
      FeedPart.Items -> Unit
    }
  }
  // Rows of a group are items of their own, which touch, so the list has no space between items, and the rest brings its own.
  val picker = @Composable { FeedPartPicker(part, Modifier.readable().padding(bottom = 16.dp), choose = choose) }
  val history = if (part == FeedPart.History) rememberHistory(app, filter) else null
  val order = if (part == FeedPart.Rules) rememberRuleOrder(app, list) else null
  val feeds by app.swirl.feeds.state.collectAsStateWithLifecycle()
  val fold = LocalSides.current
  val half = when {
    history == null -> 0
    fold == null -> history.entries.size
    else -> history.entries.size / 2
  }
  val content: LazyListScope.() -> Unit = {
    item("parts") { picker() }
    lookOnlyFeedNote(lookOnly, Modifier.readable().padding(bottom = 16.dp))
    when (part) {
      FeedPart.Rules -> if (order != null) rulesItems(app, order, feeds.feeds, state.waiting, files, fold == null)
      FeedPart.History -> if (history != null) historyItems(app, history, filter, { filter = it }, 0, half, showsFilter = true, showsEmpty = fold == null)
      FeedPart.Items -> Unit
    }
  }
  val other: (@Composable () -> Unit)? = when {
    fold == null -> null
    part == FeedPart.Rules && state.rules.isEmpty() -> { { SidePage { padding -> Box(Modifier.fillMaxSize().padding(padding), Alignment.Center) { NoRules(app, files) } } } }
    part == FeedPart.History && history != null -> {
      {
        SidePage { padding ->
          LazyColumn(Modifier.fillMaxSize(), second, roomAround(padding, padding.calculateTopPadding() + sideTop)) {
            historyItems(app, history, filter, { filter = it }, half, history.entries.size, showsFilter = false, showsEmpty = true)
          }
        }
      }
    }
    else -> null
  }
  Split(fold, other) {
    if (isMaterial) PageFrame(stringResource(R.string.feeds), actions = actions) { padding ->
      LazyColumn(
        Modifier.fillMaxSize(), list, padding.plus(PaddingValues(start = 16.dp, end = 16.dp, top = 4.dp, bottom = 16.dp + LocalFloatingSpace.current)),
        horizontalAlignment = Alignment.CenterHorizontally, content = content)
    } else WidePage(stringResource(R.string.feeds), actions) { padding ->
      LazyColumn(Modifier.fillMaxSize(), list, roomAround(padding, padding.calculateTopPadding() + 4.dp), content = content)
    }
  }
  if (isClearing) ClearDialog(app, filter) { isClearing = false }
}

/** Moving feeds and rules in and out, for all of them. */
@Composable
private fun FilesMenu(isOpen: Boolean, close: () -> Unit, files: FeedFiles, mayImport: Boolean) = DropdownMenu(isOpen, close) {
  fun act(run: () -> Unit) = {
    close()
    run()
  }
  MenuTitle(stringResource(R.string.rules))
  MenuItem(R.drawable.ic_note_add, stringResource(R.string.feeds_import_rules), isEnabled = mayImport, act = act(files.importRules))
  MenuItem(R.drawable.ic_download, stringResource(R.string.feeds_save_file), act = act { files.saveRules(null, null) })
  MenuItem(R.drawable.ic_share, stringResource(R.string.feeds_share_dots), act = act { files.shareRules(null, null) })
  MenuLine()
  MenuTitle(stringResource(R.string.feeds))
  MenuItem(R.drawable.ic_note_add, stringResource(R.string.feeds_import_feeds), isEnabled = mayImport, act = act(files.importFeeds))
  MenuItem(R.drawable.ic_download, stringResource(R.string.feeds_save_file), act = act(files.saveFeeds))
  MenuItem(R.drawable.ic_share, stringResource(R.string.feeds_share_dots), act = act(files.shareFeeds))
}

@Composable
private fun NoRules(app: AppModel, files: FeedFiles) {
  val mayChange = feedRights(app).changes
  Empty(stringResource(R.string.feeds_no_rules), stringResource(R.string.feeds_no_rules_detail), icon = if (isMaterial) R.drawable.ic_bolt else R.drawable.ic_line_bolt) {
    Button({ app.open("feeds/rule/new") }, enabled = mayChange) { Text(stringResource(R.string.new_rule_dots)) }
    OutlinedButton(files.importRules, enabled = mayChange) { Text(stringResource(R.string.feeds_import_rules)) }
  }
}

// Rules

/** The rules in the order they're shown, which is the dragged one while a row is held, and what drags them. */
private class RuleOrder(val rules: List<FeedRule>, val reorder: ReorderState)

/**
 * Dragging works on a copy of the order, which the engine hears about when it's let go, and which stays until the engine has it. On both
 * sides of a fold, the first rule opens on the other side, so that neither is empty.
 */
@Composable
private fun rememberRuleOrder(app: AppModel, list: LazyListState): RuleOrder {
  val store = app.swirl.feedRules
  val state by store.state.collectAsStateWithLifecycle()
  val fold = LocalSides.current
  val first = state.rules.firstOrNull()?.id
  LaunchedEffect(fold?.isOnFold, first) { if (fold?.isOnFold == true && first != null) app.openByItself("feeds/rule/$first") }
  DisposableEffect(Unit) {
    onDispose { if (app.byItself?.startsWith("feeds/rule/") == true && app.pages.lastOrNull() == app.byItself) app.back() }
  }
  var order by remember { mutableStateOf<List<String>?>(null) }
  var isDropped by remember { mutableStateOf(false) }
  LaunchedEffect(state.rules) {
    if (isDropped) {
      order = null
      isDropped = false
    }
  }
  LaunchedEffect(isDropped) {
    if (!isDropped) return@LaunchedEffect
    // The engine may keep the order it had, and then says nothing new.
    delay(3_000)
    order = null
    isDropped = false
  }
  val rules = order?.let { ids -> state.rules.sortedBy { ids.indexOf(it.id) } } ?: state.rules
  val reorder = rememberReorderState(list, { (it as? String)?.startsWith(RULE) == true }, { from, over ->
    order = moved(order ?: rules.map { it.id }, (from as String).removePrefix(RULE), (over as String).removePrefix(RULE))
  }) { key ->
    val id = (key as String).removePrefix(RULE)
    order?.let { store.move(id, it.indexOf(id)) }
    isDropped = true
  }
  return RuleOrder(rules, reorder)
}

private fun LazyListScope.rulesItems(app: AppModel, order: RuleOrder, feeds: List<Feed>, waiting: List<FeedWaiting>, files: FeedFiles, showsEmpty: Boolean) {
  val rules = order.rules
  if (rules.isEmpty()) {
    if (showsEmpty) item("no rules") { Centered(120.dp) { NoRules(app, files) } }
    return
  }
  itemsIndexed(rules, { _, rule -> RULE + rule.id }) { index, rule ->
    val key = RULE + rule.id
    RuleRow(
      app, rule, index, rules.size, feeds, waiting.count { it.rule == rule.id }, order.reorder, key, files,
      if (order.reorder.isLifted(key)) Modifier else Modifier.animateItem(),
    ) { to -> app.swirl.feedRules.move(rule.id, to) }
  }
  item("rules note") {
    Text(
      stringResource(R.string.feeds_rules_note), (if (isMaterial) Modifier.readable() else Modifier.fillMaxWidth()).padding(horizontal = if (isMaterial) 16.dp else 20.dp, vertical = 8.dp),
      MaterialTheme.colorScheme.onSurfaceVariant, style = MaterialTheme.typography.bodySmall)
  }
  if (waiting.isNotEmpty()) item("waiting") { Waiting(waiting, (if (isMaterial) Modifier.readable() else Modifier.fillMaxWidth()).padding(top = 16.dp)) }
}

@Composable
private fun RuleRow(
  app: AppModel, rule: FeedRule, index: Int, count: Int, feeds: List<Feed>, waiting: Int, reorder: ReorderState, key: String, files: FeedFiles, modifier: Modifier,
  move: (Int) -> Unit,
) {
  val store = app.swirl.feedRules
  val haptics = LocalHaptics.current
  val isMaterial = isMaterial
  var hasMenu by remember { mutableStateOf(false) }
  var isRemoving by remember { mutableStateOf(false) }
  var isResetting by remember { mutableStateOf(false) }
  val name = ruleName(rule)
  val mayChange = feedRights(app).changes
  val moveUp = stringResource(R.string.move_up)
  val moveDown = stringResource(R.string.move_down)
  // Another place in the list, for those who can't drag.
  val moves = listOfNotNull(
    CustomAccessibilityAction(moveUp) { move(index - 1); true }.takeIf { mayChange && index > 0 },
    CustomAccessibilityAction(moveDown) { move(index + 1); true }.takeIf { mayChange && index < count - 1 })
  val isLast = index == count - 1
  val piece = if (isMaterial) Modifier.clip(groupShape(index, count)).background(card) else Modifier.cardPiece(index, count)
  // Rows touch, as in a group: Material's with a thin gap, Swirl's own with a line.
  val width = if (isMaterial) Modifier.readable() else Modifier.fillMaxWidth()
  Column(modifier.then(width).reorderable(reorder, key).padding(bottom = if (isMaterial && !isLast) 2.dp else 0.dp)) {
    Column(piece) {
      Row(
        Modifier.fillMaxWidth()
          .combinedClickable(role = Role.Button, onLongClickLabel = stringResource(R.string.more), onLongClick = {
            haptics.lift()
            hasMenu = true
          }) { app.open("feeds/rule/${rule.id}") }
          .semantics { customActions = moves }.heightIn(min = 64.dp).padding(start = if (mayChange) 4.dp else 16.dp, end = 12.dp),
        Arrangement.spacedBy(12.dp), Alignment.CenterVertically,
      ) {
        val isHeld = reorder.isLifted(key)
        if (mayChange) Box(Modifier.dragHandle(reorder, key).size(48.dp), Alignment.Center) {
          Icon(
            painterResource(if (isMaterial) R.drawable.ic_drag else R.drawable.ic_line_handle), stringResource(R.string.drag_to_reorder), Modifier.size(24.dp),
            if (isHeld) MaterialTheme.colorScheme.primary else MaterialTheme.colorScheme.outline)
        }
        Column(Modifier.weight(1f).padding(vertical = 10.dp).alpha(if (rule.isEnabled) 1f else 0.55f), Arrangement.spacedBy(2.dp)) {
          Text(name, style = MaterialTheme.typography.bodyLarge, maxLines = 2, overflow = TextOverflow.Ellipsis)
          val quiet = MaterialTheme.colorScheme.onSurfaceVariant
          val lines = if (hasLargeText) 6 else 2
          Text(ruleWhat(rule, feeds), color = quiet, style = MaterialTheme.typography.bodySmall, maxLines = lines, overflow = TextOverflow.Ellipsis)
          Text(actionWords(rule.action, rule.action.category?.let { categoryTitle(app, it) }), color = quiet, style = MaterialTheme.typography.bodySmall, maxLines = lines, overflow = TextOverflow.Ellipsis)
          factsWords(rule, waiting).ifEmpty { null }?.let { Text(it, color = quiet, style = MaterialTheme.typography.bodySmall.copy(fontFeatureSettings = "tnum")) }
          rule.problem?.let { Text(it, color = LocalStatusColors.current.error, style = MaterialTheme.typography.bodySmall) }
        }
        Toggle(rule.isEnabled, { on ->
          haptics.switched(on)
          store.setEnabled(rule.id, on)
        }, Modifier.semantics { contentDescription = name }, isEnabled = mayChange)
        Box {
          DropdownMenu(hasMenu, { hasMenu = false }) {
            @Composable
            fun act(icon: Int, title: Int, isDangerous: Boolean = false, isEnabled: Boolean = true, run: () -> Unit) = MenuItem(icon, stringResource(title), isDangerous = isDangerous, isEnabled = isEnabled) {
              hasMenu = false
              run()
            }
            // A rule that may only be looked at opens too, and its page changes nothing.
            act(R.drawable.ic_edit, R.string.feedrule_edit_dots) { app.open("feeds/rule/${rule.id}") }
            act(R.drawable.ic_copy, R.string.feedrule_duplicate, isEnabled = mayChange && count < FeedRuleLimits.RULES) { app.open("feeds/rule/copy/${rule.id}") }
            act(R.drawable.ic_arrow_up, R.string.move_up, isEnabled = mayChange && index > 0) { move(index - 1) }
            act(R.drawable.ic_arrow_down, R.string.move_down, isEnabled = mayChange && index < count - 1) { move(index + 1) }
            act(R.drawable.ic_download, R.string.feedrule_export_one) { files.saveRules(listOf(rule.id), rule.name) }
            if (rule.series != null) act(R.drawable.ic_refresh, R.string.feedrule_reset_dots, isEnabled = mayChange) { isResetting = true }
            act(R.drawable.ic_line_trash, R.string.feedrule_clear_history, isEnabled = mayChange) { store.clearHistory(rule.id) }
            MenuLine()
            act(R.drawable.ic_delete, R.string.remove_dots, isDangerous = true, isEnabled = mayChange) { isRemoving = true }
          }
        }
      }
      if (!isMaterial && !isLast) Line(if (mayChange) 64.dp else 16.dp)
    }
  }
  if (isRemoving) RemoveRuleDialog({ isRemoving = false }) {
    isRemoving = false
    store.remove(rule.id)
  }
  if (isResetting) ResetEpisodesDialog({ isResetting = false }) {
    isResetting = false
    store.resetEpisodes(rule.id)
  }
}

/** A category's name, by its ID, or that it was removed. */
@Composable
internal fun categoryTitle(app: AppModel, id: String): String {
  val categories by app.swirl.categories.state.collectAsStateWithLifecycle()
  return categories.settings.category(id)?.name?.ifBlank { null } ?: stringResource(R.string.removed_category)
}

/** Episodes that wait for a better quality, the one that's due first first. */
@Composable
private fun Waiting(waiting: List<FeedWaiting>, modifier: Modifier) = Group(modifier.fillMaxWidth(), stringResource(R.string.feeds_waiting_title)) {
  waiting.sortedBy { it.until }.take(FeedRuleLimits.SHOWN).forEach { entry ->
    row {
      Row(
        listOf(entry.show, entry.episode).filter { it.isNotBlank() }.joinToString(" "),
        detail = listOfNotNull(stringResource(R.string.feeds_until, Format.moment(entry.until)), entry.best.ifBlank { null }?.let { stringResource(R.string.feeds_best_so_far, it) }).joinToString(" · "),
        icon = R.drawable.ic_schedule, iconColor = LocalStatusColors.current.warning)
    }
  }
}

@Composable
internal fun RemoveRuleDialog(close: () -> Unit, remove: () -> Unit) {
  val haptics = LocalHaptics.current
  LaunchedEffect(Unit) { haptics.warning() }
  AlertDialog(
    close, { TextButton(remove) { Text(stringResource(R.string.feedrule_remove), color = MaterialTheme.colorScheme.error) } },
    dismissButton = { TextButton(close) { Text(stringResource(R.string.cancel)) } }, title = { Text(stringResource(R.string.feedrule_remove_title)) },
    text = { Text(stringResource(R.string.feedrule_remove_note)) })
}

@Composable
internal fun ResetEpisodesDialog(close: () -> Unit, reset: () -> Unit) {
  val haptics = LocalHaptics.current
  LaunchedEffect(Unit) { haptics.warning() }
  AlertDialog(
    close, { TextButton(reset) { Text(stringResource(R.string.feedrule_reset), color = MaterialTheme.colorScheme.error) } },
    dismissButton = { TextButton(close) { Text(stringResource(R.string.cancel)) } }, title = { Text(stringResource(R.string.feedrule_reset_title)) },
    text = { Text(stringResource(R.string.feedrule_reset_note)) })
}

// History

/** Everything that was downloaded, asked of the engine whenever the newest of it changes, and what of it is shown. */
private class History(val all: List<FeedHistoryEntry>, val entries: List<FeedHistoryEntry>, val hasLoaded: Boolean)

@Composable
private fun rememberHistory(app: AppModel, filter: HistoryFilter): History {
  val store = app.swirl.feedRules
  val state by store.state.collectAsStateWithLifecycle()
  var all by remember { mutableStateOf<List<FeedHistoryEntry>?>(null) }
  LaunchedEffect(state.history) {
    all = try {
      store.history()
    } catch (e: CancellationException) {
      throw e
    } catch (e: Exception) {
      // The newest hundred came with the rules.
      state.history
    }
  }
  val known = all ?: state.history
  return History(known, shownHistory(known, filter, null), all != null)
}

/** History from one place to another, for each side of a fold. Where there's nothing, the side that says so is the second one. */
private fun LazyListScope.historyItems(
  app: AppModel, history: History, filter: HistoryFilter, choose: (HistoryFilter) -> Unit, from: Int, to: Int, showsFilter: Boolean, showsEmpty: Boolean,
) {
  if (showsFilter && history.all.isNotEmpty()) item("filter") { HistoryFilterRow(app, filter, choose) }
  if (showsEmpty && history.entries.isEmpty() && history.hasLoaded) item("nothing") {
    Centered(160.dp) {
      if (history.all.isEmpty()) Empty(stringResource(R.string.feeds_no_history), stringResource(R.string.feeds_history_detail), icon = if (isMaterial) R.drawable.ic_schedule else R.drawable.ic_line_tray)
      else Empty(stringResource(R.string.feeds_nothing_here), stringResource(R.string.feeds_history_none), icon = if (isMaterial) R.drawable.ic_inbox else R.drawable.ic_line_tray)
    }
  }
  val shown = history.entries.subList(from.coerceIn(0, history.entries.size), to.coerceIn(from.coerceIn(0, history.entries.size), history.entries.size))
  itemsIndexed(shown, { _, entry -> "history:" + entry.id }) { index, entry -> HistoryRow(app, entry, index, shown.size, Modifier.animateItem()) }
}

@Composable
private fun HistoryFilterRow(app: AppModel, filter: HistoryFilter, choose: (HistoryFilter) -> Unit) {
  val state by app.swirl.feedRules.state.collectAsStateWithLifecycle()
  val choices = listOf(HistoryFilter.All, HistoryFilter.ByHand) + state.rules.map { HistoryFilter.Rule(it.id) }
  val rules = state.rules
  Group((if (isMaterial) Modifier.readable() else Modifier.fillMaxWidth()).padding(bottom = 16.dp)) {
    row {
      ChoiceRow(stringResource(R.string.feeds_downloaded_by), choices, filter.takeIf { it in choices } ?: HistoryFilter.All, { choice ->
        when (choice) {
          HistoryFilter.All -> stringResource(R.string.feeds_all_and_hand)
          HistoryFilter.ByHand -> stringResource(R.string.feeds_by_hand)
          is HistoryFilter.Rule -> rules.firstOrNull { it.id == choice.id }?.let { ruleName(it) }.orEmpty()
        }
      }, icon = R.drawable.ic_filter, choose = choose)
    }
  }
}

@Composable
private fun HistoryRow(app: AppModel, entry: FeedHistoryEntry, index: Int, count: Int, modifier: Modifier) {
  val transfers by app.transfers.state.collectAsStateWithLifecycle()
  val haptics = LocalHaptics.current
  val isMaterial = isMaterial
  var hasMenu by remember { mutableStateOf(false) }
  val transfer = entry.torrent?.takeIf { id -> transfers.torrents.any { it.id == id } }
  val status = LocalStatusColors.current
  val (icon, color, outcome) = when (entry.outcome) {
    "alreadyThere" -> Triple(R.drawable.ic_remove, MaterialTheme.colorScheme.onSurfaceVariant, stringResource(R.string.feeds_already))
    "failed" -> Triple(R.drawable.ic_warning, status.error, stringResource(R.string.feeds_failed))
    else -> Triple(R.drawable.ic_check_circle, status.upload, stringResource(R.string.in_your_list))
  }
  val by = if (entry.rule == null) stringResource(R.string.feeds_by_hand) else entry.ruleName.ifBlank { stringResource(R.string.rule) }
  val piece = if (isMaterial) Modifier.clip(groupShape(index, count)).background(card) else Modifier.cardPiece(index, count)
  Column((if (isMaterial) modifier.readable() else modifier.fillMaxWidth()).padding(bottom = if (isMaterial && index < count - 1) 2.dp else 0.dp)) {
    Column(piece) {
      Row(
        Modifier.fillMaxWidth().combinedClickable(role = Role.Button, onLongClickLabel = stringResource(R.string.more), onLongClick = {
          haptics.lift()
          hasMenu = true
        }) { if (transfer != null) app.open("transfer/$transfer") else hasMenu = true }
          .semantics(mergeDescendants = true) {}.heightIn(min = 60.dp).padding(horizontal = if (isMaterial) 16.dp else 20.dp, vertical = 10.dp),
        Arrangement.spacedBy(16.dp), Alignment.CenterVertically,
      ) {
        Icon(painterResource(icon), outcome, Modifier.size(24.dp), color)
        Column(Modifier.weight(1f), Arrangement.spacedBy(2.dp)) {
          Text(entry.title, style = MaterialTheme.typography.bodyLarge, maxLines = if (hasLargeText) 6 else 2, overflow = TextOverflow.Ellipsis)
          Text(
            listOfNotNull(Format.moment(entry.date), by, entry.feedTitle.ifBlank { null }, entry.episode).joinToString(" · "), color = MaterialTheme.colorScheme.onSurfaceVariant,
            style = MaterialTheme.typography.bodySmall, maxLines = if (hasLargeText) 4 else 2, overflow = TextOverflow.Ellipsis)
          entry.message?.takeIf { entry.outcome == "failed" }?.let { Text(it, color = status.error, style = MaterialTheme.typography.bodySmall) }
        }
        Box {
          DropdownMenu(hasMenu, { hasMenu = false }) {
            if (transfer != null) MenuItem(R.drawable.ic_arrow_forward, stringResource(R.string.feeds_show_transfer)) {
              hasMenu = false
              app.open("transfer/$transfer")
            }
            MenuItem(R.drawable.ic_copy, stringResource(R.string.feeds_copy_title)) {
              hasMenu = false
              app.copy(entry.title)
            }
          }
        }
      }
      if (!isMaterial && index < count - 1) Line(60.dp)
    }
  }
}

@Composable
private fun ClearDialog(app: AppModel, filter: HistoryFilter, close: () -> Unit) {
  val haptics = LocalHaptics.current
  val state by app.swirl.feedRules.state.collectAsStateWithLifecycle()
  LaunchedEffect(Unit) { haptics.warning() }
  val rule = (filter as? HistoryFilter.Rule)?.let { chosen -> state.rules.firstOrNull { it.id == chosen.id } }
  AlertDialog(
    close,
    {
      TextButton({
        close()
        app.swirl.feedRules.clearHistory(rule?.id)
      }) { Text(stringResource(R.string.feeds_clear_history), color = MaterialTheme.colorScheme.error) }
    },
    dismissButton = { TextButton(close) { Text(stringResource(R.string.cancel)) } },
    title = { Text(if (rule != null) stringResource(R.string.feeds_clear_rule_title, ruleName(rule)) else stringResource(R.string.feeds_clear_all_title)) },
    text = { Text(stringResource(R.string.feeds_clear_note)) })
}

// The chosen feed on the page of its items

/** What downloads from the chosen feed by itself, a new rule for it, and its settings. */
@Composable
fun FeedRuleBar(app: AppModel, feed: Feed, modifier: Modifier, showRules: () -> Unit) {
  val state by app.swirl.feedRules.state.collectAsStateWithLifecycle()
  val count = rulesReading(state.rules, feed.id)
  val isMaterial = isMaterial
  val shape = if (isMaterial) MaterialTheme.shapes.extraLarge else androidx.compose.foundation.shape.RoundedCornerShape(18.dp)
  Row(
    modifier.fillMaxWidth().clip(shape).background(card).heightIn(min = 56.dp).padding(start = 16.dp, end = 4.dp),
    Arrangement.spacedBy(4.dp), Alignment.CenterVertically,
  ) {
    Row(
      Modifier.weight(1f).heightIn(min = 48.dp).clip(shape).combinedClickable(role = Role.Button, onClick = showRules).padding(vertical = 8.dp),
      Arrangement.spacedBy(12.dp), Alignment.CenterVertically,
    ) {
      Icon(painterResource(if (isMaterial) R.drawable.ic_bolt else R.drawable.ic_line_bolt), null, Modifier.size(22.dp), MaterialTheme.colorScheme.primary)
      Text(
        if (count == 0) stringResource(R.string.feeds_rules_none) else stringResource(R.string.feeds_rules_count, count), style = MaterialTheme.typography.bodyMedium,
        maxLines = if (hasLargeText) 4 else 2, overflow = TextOverflow.Ellipsis)
    }
    feed.problem?.let { problem -> Icon(painterResource(R.drawable.ic_warning), problem, Modifier.padding(horizontal = 4.dp).size(20.dp), LocalStatusColors.current.warning) }
    ActionIcon(R.drawable.ic_add, stringResource(R.string.new_rule_dots), isEnabled = feedRights(app).changes && state.rules.size < FeedRuleLimits.RULES, color = MaterialTheme.colorScheme.primary) {
      app.open("feeds/rule/new/${feed.id}")
    }
    ActionIcon(R.drawable.ic_settings, stringResource(R.string.feed_settings_dots), color = MaterialTheme.colorScheme.primary) { app.open("feeds/feed/${feed.id}") }
  }
}

/** A page about feeds that opens over the Feeds page, or beside it: "feeds/rule/…" or "feeds/feed/<id>". */
@Composable
fun FeedPage(app: AppModel, page: String, back: () -> Unit) {
  val parts = page.split('/')
  when (parts.firstOrNull()) {
    "rule" -> FeedRuleEditor(app, parts.drop(1), back)
    "feed" -> FeedSettingsPage(app, parts.getOrNull(1).orEmpty(), back)
  }
}
