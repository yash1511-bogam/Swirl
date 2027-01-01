package app.bitrig.swirl.ui.categories

import androidx.annotation.StringRes
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material3.Icon
import androidx.compose.material3.LocalTextStyle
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
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.CustomAccessibilityAction
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.customActions
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import app.bitrig.swirl.R
import app.bitrig.swirl.engine.CategoryCondition
import app.bitrig.swirl.engine.CategoryRule
import app.bitrig.swirl.engine.FileSkipRules
import app.bitrig.swirl.feel.LocalHaptics
import app.bitrig.swirl.feel.ReorderState
import app.bitrig.swirl.feel.dragHandle
import app.bitrig.swirl.feel.reorderable
import app.bitrig.swirl.feel.rememberReorderState
import app.bitrig.swirl.system.Format
import app.bitrig.swirl.ui.AppModel
import app.bitrig.swirl.ui.add.Line
import app.bitrig.swirl.ui.add.PlainField
import app.bitrig.swirl.ui.add.codeStyle
import app.bitrig.swirl.ui.detail.cardPiece
import app.bitrig.swirl.ui.parts.ChoiceRow
import app.bitrig.swirl.ui.parts.GroupScope
import app.bitrig.swirl.ui.parts.Group
import app.bitrig.swirl.ui.parts.LocalFloatingSpace
import app.bitrig.swirl.ui.parts.LocalMayChange
import app.bitrig.swirl.ui.parts.OutlinedTextField
import app.bitrig.swirl.ui.parts.SectionTitle
import app.bitrig.swirl.ui.parts.SwitchRow
import app.bitrig.swirl.ui.parts.TextDialog
import app.bitrig.swirl.ui.parts.Toggle
import app.bitrig.swirl.ui.parts.card
import app.bitrig.swirl.ui.parts.groupShape
import app.bitrig.swirl.ui.parts.hasLargeText
import app.bitrig.swirl.ui.parts.plus
import app.bitrig.swirl.ui.parts.readable
import app.bitrig.swirl.ui.theme.isMaterial
import java.util.UUID
import kotlinx.serialization.json.JsonPrimitive
import java.util.concurrent.atomic.AtomicReference
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.withTimeoutOrNull

// Settings › Categories: the categories and their order, the rules that choose them, and the files every transfer leaves out.

private const val CATEGORY = "c:"
private const val RULE = "r:"

/** The new place of a row that's dragged over another one. */
private fun moved(order: List<String>, from: String, over: String): List<String> {
  val list = order.toMutableList()
  val target = list.indexOf(over)
  if (target < 0 || from !in list) return order
  list.remove(from)
  list.add(target.coerceIn(0, list.size), from)
  return list
}

@Composable
fun CategoriesPage(app: AppModel, back: (() -> Unit)?) {
  val store = app.swirl.categories
  val state by store.state.collectAsStateWithLifecycle()
  val transfers by app.transfers.state.collectAsStateWithLifecycle()
  val settings = state.settings
  val haptics = LocalHaptics.current
  val list = rememberLazyListState()
  var isNaming by remember { mutableStateOf(false) }
  // What there was before one was added, so that the new one can be opened once the engine has it.
  var before by remember { mutableStateOf<Set<String>?>(null) }
  LaunchedEffect(before) {
    val known = before ?: return@LaunchedEffect
    val new = withTimeoutOrNull(10_000) { store.state.first { now -> now.settings.categories.any { it.id !in known } } }?.settings?.categories?.firstOrNull { it.id !in known }
    before = null
    if (new != null) {
      haptics.success()
      app.open("settings/category/" + new.id)
    }
  }

  // Dragging works on a copy of the order, which the engine hears about when it's let go.
  var categoryOrder by remember { mutableStateOf<List<String>?>(null) }
  var ruleOrder by remember { mutableStateOf<List<String>?>(null) }
  var isDropped by remember { mutableStateOf(false) }
  val categories = categoryOrder?.let { order -> settings.categories.sortedBy { order.indexOf(it.id) } } ?: settings.categories
  val rules = ruleOrder?.let { order -> settings.rules.sortedBy { order.indexOf(it.id) } } ?: settings.rules
  // A row only changes places with rows of its own list.
  val lifted = remember { AtomicReference<ReorderState?>(null) }
  val reorder = rememberReorderState(list, { key ->
    val held = lifted.get()?.held as? String
    key is String && held != null && key.take(2) == held.take(2)
  }, { from, over ->
    val key = (from as String).drop(2)
    val target = (over as String).drop(2)
    if (from.startsWith(CATEGORY)) categoryOrder = moved(categoryOrder ?: categories.map { it.id }, key, target)
    else ruleOrder = moved(ruleOrder ?: rules.map { it.id }, key, target)
  }) { key ->
    val id = (key as String).drop(2)
    if (key.startsWith(CATEGORY)) categoryOrder?.let { store.reorder(id, it.indexOf(id)) } else ruleOrder?.let { store.reorderRule(id, it.indexOf(id)) }
    isDropped = true
  }
  lifted.set(reorder)
  // The order that was let go of stays until the engine has it, so that the row doesn't jump back for a moment.
  LaunchedEffect(settings.categories, settings.rules) {
    if (isDropped) {
      categoryOrder = null
      ruleOrder = null
      isDropped = false
    }
  }
  LaunchedEffect(isDropped) {
    if (!isDropped) return@LaunchedEffect
    // The engine may keep the order it had, and then says nothing new.
    delay(3_000)
    categoryOrder = null
    ruleOrder = null
    isDropped = false
  }

  val moveUp = stringResource(R.string.move_up)
  val moveDown = stringResource(R.string.move_down)
  /** Another place in the list, for those who can't drag. */
  fun moves(index: Int, count: Int, move: (Int) -> Unit) = listOfNotNull(
    CustomAccessibilityAction(moveUp) { move(index - 1); true }.takeIf { index > 0 },
    CustomAccessibilityAction(moveDown) { move(index + 1); true }.takeIf { index < count - 1 })
  // A server's categories only take changes from a device that manages it there: then they're shown as they are.
  val mayChange = mayChangeCategories(app)
  val lookOnly = lookOnlyCategoryWords(app, mayChange)

  CategoryPageFrame(stringResource(R.string.categories), back, mayChange) { padding ->
    LazyColumn(
      Modifier.fillMaxSize(), list, padding.plus(PaddingValues(start = 16.dp, end = 16.dp, top = 4.dp, bottom = 16.dp + LocalFloatingSpace.current)),
      horizontalAlignment = Alignment.CenterHorizontally,
    ) {
      lookOnlyCategoryNote(lookOnly)
      item("categories title") { SectionTitle(stringResource(R.string.categories), Modifier.readable()) }
      itemsIndexed(categories, { _, category -> CATEGORY + category.id }) { index, category ->
        val key = CATEGORY + category.id
        val count = state.counts[category.id] ?: transfers.torrents.count { it.category == category.id }
        val detail = listOfNotNull(stringResource(R.string.category_count, count), placeSummary(app, category)).joinToString(" · ")
        PieceRow(
          index, categories.size + 1, Modifier.readable().then(if (reorder.isLifted(key)) Modifier else Modifier.animateItem()).reorderable(reorder, key),
          if (mayChange) moves(index, categories.size) { store.reorder(category.id, it) } else emptyList(), { app.open("settings/category/" + category.id) },
          start = {
            Handle(reorder, key, mayChange)
            CategoryDot(category.colour, size = 14.dp)
          },
        ) { Words(category.name, detail) }
      }
      item("new category") {
        PieceRow(categories.size, categories.size + 1, Modifier.readable(), emptyList(), { isNaming = true }, isEnabled = mayChange, start = { AddSign() }) {
          Text(stringResource(R.string.new_category_dots), color = MaterialTheme.colorScheme.primary, style = MaterialTheme.typography.bodyLarge)
        }
      }
      item("categories note") { Footer(stringResource(R.string.categories_note)) }

      item("rules title") { SectionTitle(stringResource(R.string.rules), Modifier.readable().padding(top = 16.dp)) }
      itemsIndexed(rules, { _, rule -> RULE + rule.id }) { index, rule ->
        val key = RULE + rule.id
        val name = rule.name.ifBlank { ruleTitle(rule) }
        PieceRow(
          index, rules.size + 1, Modifier.readable().then(if (reorder.isLifted(key)) Modifier else Modifier.animateItem()).reorderable(reorder, key),
          if (mayChange) moves(index, rules.size) { store.reorderRule(rule.id, it) } else emptyList(), { app.open("settings/rule/" + rule.id) },
          start = { Handle(reorder, key, mayChange) },
          end = {
            // The switch is a stop of its own for TalkBack, so it says which rule it turns on or off.
            Toggle(rule.isEnabled, { on ->
              haptics.switched(on)
              store.save(rule.copy(isEnabled = on))
            }, Modifier.semantics { contentDescription = name })
          },
        ) {
          Box(Modifier.alpha(if (rule.isEnabled) 1f else 0.5f)) {
            Words(name, ruleSummary(app, rule))
          }
        }
      }
      item("new rule") {
        PieceRow(
          rules.size, rules.size + 1, Modifier.readable(), emptyList(), { app.open("settings/rule/" + UUID.randomUUID().toString().uppercase()) }, isEnabled = settings.categories.isNotEmpty() && mayChange,
          start = { AddSign() },
        ) { Text(stringResource(R.string.new_rule_dots), color = MaterialTheme.colorScheme.primary, style = MaterialTheme.typography.bodyLarge) }
      }
      item("rules note") { Footer(stringResource(R.string.rules_note)) }

      item("fallback") {
        Group(Modifier.readable().padding(top = 16.dp)) {
          row {
            ChoiceRow(
              stringResource(R.string.fallback), listOf<String?>(null) + settings.categories.map { it.id }, settings.fallback?.takeIf { settings.category(it) != null },
              { id -> id?.let { settings.category(it)?.name } ?: stringResource(R.string.no_category) }, isEnabled = settings.categories.isNotEmpty(),
            ) { store.setFallback(it) }
          }
        }
      }
      item("skip") {
        Group(Modifier.readable().padding(top = 16.dp), stringResource(R.string.skip_title), stringResource(R.string.skip_note)) { skipRows(settings.skip) { store.setSkip(it) } }
      }
    }
  }
  if (isNaming) TextDialog(
    stringResource(R.string.new_category), "", stringResource(R.string.name), stringResource(R.string.add), { isNaming = false }, hint = stringResource(R.string.category_name_hint),
  ) { name ->
    isNaming = false
    before = settings.categories.map { it.id }.toSet()
    store.add(name)
  }
}

/** A rule without a name of its own is called after its category. */
@Composable
internal fun ruleTitle(rule: CategoryRule): String = stringResource(R.string.into_category, categoryName(rule.category))

/** What a rule asks, in a line. */
@Composable
internal fun ruleSummary(app: AppModel, rule: CategoryRule): String {
  val words = rule.conditions.map { conditionWords(app, it) }
  val joined = words.joinToString(if (rule.needsAll) " · " else " | ")
  return if (rule.name.isBlank()) joined else stringResource(R.string.into_category, categoryName(rule.category)) + " · " + joined
}

/** What a condition asks, in a few words. */
@Composable
internal fun conditionWords(app: AppModel, condition: CategoryCondition): String {
  val type = stringResource(typeName(condition.type))
  val value = when (condition.type) {
    "name" -> condition.match?.let { stringResource(matchName(it.kind)) + " · " + it.text }.orEmpty()
    "size" -> listOfNotNull(
      condition.atLeast?.let { stringResource(R.string.size_at_least) + " " + Format.bytes(it) }, condition.atMost?.let { stringResource(R.string.size_at_most) + " " + Format.bytes(it) },
    ).joinToString(" · ")
    "kind" -> stringResource(kindName(condition.text.orEmpty()))
    "private" -> stringResource(if ((condition.value as? JsonPrimitive)?.content == "false") R.string.public_word else R.string.private_word)
    "feed" -> app.swirl.feeds.state.collectAsStateWithLifecycle().value.feeds.firstOrNull { it.id == condition.text }?.title ?: condition.text.orEmpty()
    "watchedFolder" -> app.settings.values.watchedFolders.folders.firstOrNull { it.id == condition.text }?.name ?: condition.text.orEmpty()
    else -> condition.text.orEmpty()
  }
  return if (value.isEmpty()) type else "$type · $value"
}

@StringRes
internal fun typeName(type: String): Int = when (type) {
  "name" -> R.string.name
  "tracker" -> R.string.condition_tracker
  "size" -> R.string.size
  "kind" -> R.string.condition_kind
  "private" -> R.string.condition_private
  "feed" -> R.string.condition_feed
  else -> R.string.condition_folder
}

@StringRes
internal fun matchName(kind: String): Int = when (kind) {
  "doesNotContain" -> R.string.match_not_contains
  "startsWith" -> R.string.match_starts
  "endsWith" -> R.string.match_ends
  "equals" -> R.string.match_equals
  "wildcard" -> R.string.match_wildcard
  "containsAnyWord" -> R.string.match_any_word
  else -> R.string.match_contains
}

@StringRes
internal fun kindName(kind: String): Int = when (kind) {
  "video" -> R.string.video
  "audio" -> R.string.audio
  "image" -> R.string.kind_image
  "book" -> R.string.kind_book
  "document" -> R.string.kind_document
  "archive" -> R.string.kind_archive
  "diskImage" -> R.string.kind_disk
  "software" -> R.string.kind_software
  else -> R.string.kind_other
}

// Rows of a list that can be dragged, which look like the rows of a group

/** One row of a group that's drawn row by row, because its rows are items of a list. */
@Composable
internal fun PieceRow(
  index: Int, count: Int, modifier: Modifier, moves: List<CustomAccessibilityAction>, open: () -> Unit, isEnabled: Boolean = true, start: @Composable () -> Unit = {},
  end: (@Composable () -> Unit)? = null, content: @Composable () -> Unit,
) {
  val isMaterial = isMaterial
  val isLast = index == count - 1
  Column(modifier.fillMaxWidth().padding(bottom = if (isMaterial && !isLast) 2.dp else 0.dp)) {
    val piece = if (isMaterial) Modifier.clip(groupShape(index, count)).background(card) else Modifier.cardPiece(index, count)
    Column(piece) {
      Row(
        Modifier.fillMaxWidth().clickable(isEnabled, role = Role.Button, onClick = open).semantics { if (moves.isNotEmpty()) customActions = moves }.heightIn(min = 60.dp)
          .alpha(if (isEnabled) 1f else 0.45f).padding(start = 4.dp, end = if (end == null) 16.dp else 12.dp),
        Arrangement.spacedBy(12.dp), Alignment.CenterVertically,
      ) {
        start()
        Box(Modifier.weight(1f).padding(vertical = 8.dp)) { content() }
        if (end != null) end() else Icon(painterResource(R.drawable.ic_chevron_right), null, Modifier.size(22.dp), MaterialTheme.colorScheme.outline)
      }
      if (!isMaterial && !isLast) Line(56.dp)
    }
  }
}

/** What picks a row up, as soon as it's touched, and as large as a finger. Where the order can't be changed, it only keeps the row's place. */
@Composable
private fun Handle(reorder: ReorderState, key: String, isEnabled: Boolean) {
  val isHeld = reorder.isLifted(key)
  Box((if (isEnabled) Modifier.dragHandle(reorder, key) else Modifier.alpha(0.45f)).size(48.dp), Alignment.Center) {
    Icon(
      painterResource(if (isMaterial) R.drawable.ic_drag else R.drawable.ic_line_handle), if (isEnabled) stringResource(R.string.drag_to_reorder) else null, Modifier.size(24.dp),
      if (isHeld) MaterialTheme.colorScheme.primary else MaterialTheme.colorScheme.outline)
  }
}

@Composable
private fun AddSign() = Box(Modifier.size(48.dp), Alignment.Center) { Icon(painterResource(R.drawable.ic_add), null, Modifier.size(24.dp), MaterialTheme.colorScheme.primary) }

@Composable
private fun Words(title: String, detail: String) = Column {
  Text(title, style = MaterialTheme.typography.bodyLarge, maxLines = 2, overflow = TextOverflow.Ellipsis)
  if (detail.isNotEmpty()) Text(detail, color = MaterialTheme.colorScheme.onSurfaceVariant, style = MaterialTheme.typography.bodySmall, maxLines = 3, overflow = TextOverflow.Ellipsis)
}

@Composable
internal fun Footer(text: String) = Text(
  text, Modifier.readable().padding(horizontal = if (isMaterial) 16.dp else 20.dp, vertical = 8.dp), MaterialTheme.colorScheme.onSurfaceVariant, style = MaterialTheme.typography.bodySmall)

// Fields

/**
 * Text that's typed in a row of a group: Material's field with its name above, or the iPhone's, with its name beside it and the text at the end.
 * It only takes typing where the page may change what it shows (`LocalMayChange`).
 * @param isCode For what's typed exactly, such as patterns.
 */
@Composable
internal fun FieldRow(
  title: String, value: String, change: (String) -> Unit, hint: String = "", keyboard: KeyboardOptions = KeyboardOptions(imeAction = ImeAction.Done), isCode: Boolean = false,
  isError: Boolean = false,
) {
  val style = if (isCode) codeStyle else MaterialTheme.typography.bodyLarge
  val mayChange = LocalMayChange.current
  if (isMaterial) {
    OutlinedTextField(
      value, change, Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 8.dp), mayChange, textStyle = if (isCode) codeStyle else LocalTextStyle.current, label = { Text(title) },
      placeholder = if (hint.isEmpty()) null else { { Text(hint) } }, isError = isError, keyboardOptions = keyboard, singleLine = true, shape = MaterialTheme.shapes.large)
  } else if (hasLargeText) Column(Modifier.fillMaxWidth().alpha(if (mayChange) 1f else 0.45f).padding(horizontal = 20.dp, vertical = 8.dp), Arrangement.spacedBy(4.dp)) {
    // Large words need the whole width, so the field goes below its name.
    Text(title, color = if (isError) MaterialTheme.colorScheme.error else MaterialTheme.colorScheme.onSurface, style = MaterialTheme.typography.bodyLarge)
    PlainField(value, change, title, Modifier.fillMaxWidth().heightIn(min = 48.dp), hint, mayChange, style = style, keyboardOptions = keyboard)
  } else Row(Modifier.fillMaxWidth().heightIn(min = 54.dp).alpha(if (mayChange) 1f else 0.45f).padding(horizontal = 20.dp, vertical = 8.dp), Arrangement.spacedBy(12.dp), Alignment.CenterVertically) {
    Text(title, color = if (isError) MaterialTheme.colorScheme.error else MaterialTheme.colorScheme.onSurface, style = MaterialTheme.typography.bodyLarge)
    PlainField(value, change, title, Modifier.weight(1f), hint, mayChange, style = style, isAtEnd = true, keyboardOptions = keyboard)
  }
}

/** Words or endings, typed with commas between them, kept as the list the engine has. */
@Composable
private fun ListField(title: String, list: List<String>, hint: String, parse: (String) -> List<String>, change: (List<String>) -> Unit) {
  var text by remember { mutableStateOf(list.joinToString(", ")) }
  // A change from elsewhere comes in, but not what's only being typed.
  LaunchedEffect(list) { if (parse(text) != list) text = list.joinToString(", ") }
  FieldRow(title, text, {
    text = it
    val parsed = parse(it)
    if (parsed != list) change(parsed)
  }, hint)
}

/** The files to leave out: of every transfer, or of a category's. */
internal fun GroupScope.skipRows(skip: FileSkipRules, change: (FileSkipRules) -> Unit) {
  row { SwitchRow(stringResource(R.string.skip_samples), skip.skipsSamples, stringResource(R.string.skip_samples_detail)) { change(skip.copy(skipsSamples = it)) } }
  row { ListField(stringResource(R.string.skip_endings), skip.endings, "nfo, exe, txt", ::endings) { change(skip.copy(endings = it)) } }
  row { ListField(stringResource(R.string.skip_words), skip.words, "sample, trailer", ::words) { change(skip.copy(words = it)) } }
}

/** Space between the groups of a page whose list has none of its own. */
@Composable
internal fun Gap() = Spacer(Modifier.height(16.dp))
