package app.bitrig.swirl.ui.categories

import androidx.annotation.StringRes
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.selected
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import app.bitrig.swirl.R
import app.bitrig.swirl.engine.AfterwardsStatus
import app.bitrig.swirl.engine.Torrent
import app.bitrig.swirl.engine.TransferCategory
import app.bitrig.swirl.feel.LocalHaptics
import app.bitrig.swirl.store.Swirl
import app.bitrig.swirl.system.Format
import app.bitrig.swirl.ui.AppModel
import app.bitrig.swirl.ui.Filter
import app.bitrig.swirl.ui.SheetContent
import app.bitrig.swirl.ui.add.MenuItem
import app.bitrig.swirl.ui.add.MenuLine
import app.bitrig.swirl.ui.add.MenuRow
import app.bitrig.swirl.ui.add.placeName
import app.bitrig.swirl.ui.detail.ActLine
import app.bitrig.swirl.ui.detail.Fact
import app.bitrig.swirl.ui.detail.InfoCard
import app.bitrig.swirl.ui.parts.Bar
import app.bitrig.swirl.ui.parts.DropdownMenuItem
import app.bitrig.swirl.ui.parts.Empty
import app.bitrig.swirl.ui.parts.FilledTonalButton
import app.bitrig.swirl.ui.parts.FilterChip
import app.bitrig.swirl.ui.parts.Group
import app.bitrig.swirl.ui.parts.LinkRow
import app.bitrig.swirl.ui.parts.LocalMayChange
import app.bitrig.swirl.ui.parts.Row
import app.bitrig.swirl.ui.parts.Sheet
import app.bitrig.swirl.ui.parts.TextButton
import app.bitrig.swirl.ui.parts.readable
import app.bitrig.swirl.ui.theme.LocalIsDark
import app.bitrig.swirl.ui.theme.LocalStatusColors

// Categories wherever transfers are: filters, menus, the sheet that moves many at once, and a transfer's page.

/** A category's colour, the same as on the iPhone. "plain" is the accent. */
@Composable
fun categoryColor(colour: String): Color {
  val isDark = LocalIsDark.current
  fun pick(light: Long, dark: Long) = Color(if (isDark) dark else light)
  return when (colour) {
    "red" -> pick(0xFFFF3B30, 0xFFFF453A)
    "orange" -> pick(0xFFFF9500, 0xFFFF9F0A)
    // A little darker than the iPhone's, so that it can be seen on white.
    "yellow" -> pick(0xFFE0A800, 0xFFFFD60A)
    "green" -> pick(0xFF34C759, 0xFF30D158)
    "mint" -> pick(0xFF00C7BE, 0xFF63E6E2)
    "teal" -> pick(0xFF30B0C7, 0xFF40C8E0)
    "blue" -> pick(0xFF007AFF, 0xFF0A84FF)
    "indigo" -> pick(0xFF5856D6, 0xFF5E5CE6)
    "purple" -> pick(0xFFAF52DE, 0xFFBF5AF2)
    "pink" -> pick(0xFFFF2D55, 0xFFFF375F)
    "brown" -> pick(0xFFA2845E, 0xFFAC8E68)
    "grey" -> pick(0xFF8E8E93, 0xFF98989D)
    else -> MaterialTheme.colorScheme.primary
  }
}

/** What a colour is called, for those who can't see it. */
@StringRes
fun colourName(colour: String): Int = when (colour) {
  "red" -> R.string.colour_red
  "orange" -> R.string.colour_orange
  "yellow" -> R.string.colour_yellow
  "green" -> R.string.colour_green
  "mint" -> R.string.colour_mint
  "teal" -> R.string.colour_teal
  "blue" -> R.string.colour_blue
  "indigo" -> R.string.colour_indigo
  "purple" -> R.string.colour_purple
  "pink" -> R.string.colour_pink
  "brown" -> R.string.colour_brown
  "grey" -> R.string.colour_grey
  else -> R.string.colour_plain
}

/** A category's sign: a dot in its colour. It's only decoration, as the name is always beside it. */
@Composable
fun CategoryDot(colour: String, modifier: Modifier = Modifier, size: Dp = 12.dp) =
  Box(modifier.size(size).clearAndSetSemantics {}.background(categoryColor(colour), CircleShape))

/** Every category, in the person's order. */
@Composable
fun categoriesOf(app: AppModel): List<TransferCategory> {
  val state by app.swirl.categories.state.collectAsStateWithLifecycle()
  return state.settings.categories
}

/** A category's name as it is now, also where only its ID is known, such as in a filter. */
@Composable
fun categoryName(id: String): String {
  val state by Swirl.get(LocalContext.current).categories.state.collectAsStateWithLifecycle()
  return state.settings.category(id)?.name?.ifBlank { null } ?: stringResource(R.string.removed_category)
}

/** Where a category puts its transfers, if it has a place of its own. */
@Composable
fun placeSummary(app: AppModel, category: TransferCategory): String? = category.place?.location()?.let { placeName(app, it) }

/**
 * Puts transfers into a category, with its place, limits, seeding goals and priority, or takes them out of theirs. Their files move in the
 * background, and the notice at the edge of the screen follows it and can undo it.
 */
fun AppModel.moveToCategory(ids: Set<String>, category: TransferCategory?) {
  // Only transfers there are: a selection can hold a mark that's no transfer at all.
  val known = transfers.state.value.torrents.mapTo(HashSet()) { it.id }
  val chosen = ids.filterTo(LinkedHashSet()) { it in known }
  if (chosen.isEmpty()) return
  val store = swirl.categories
  val title = if (category != null) localized.getString(R.string.into_category, category.name) else localized.getString(R.string.batch_out)
  BatchNotices.begin(title, store.state.value.batches)
  store.assign(chosen, category?.id, appliesSettings = category != null)
}

/** The categories the chosen transfers are in, with none as null. Only ones that still exist count. */
private fun current(chosen: List<Torrent>, categories: List<TransferCategory>): Set<String?> =
  chosen.map { torrent -> torrent.category?.takeIf { id -> categories.any { it.id == id } } }.toSet()

/** The categories to choose from in a menu, with none and the way to the settings. */
@Composable
internal fun CategoryChoices(app: AppModel, ids: Set<String>, close: () -> Unit) {
  val transfers by app.transfers.state.collectAsStateWithLifecycle()
  val categories = categoriesOf(app)
  val haptics = LocalHaptics.current
  val now = current(transfers.torrents.filter { it.id in ids }, categories)
  categories.forEach { category ->
    val isOn = now == setOf(category.id)
    DropdownMenuItem(
      { Text(category.name, Modifier.fillMaxWidth(), maxLines = 1, overflow = TextOverflow.Ellipsis) },
      {
        if (!isOn) haptics.select()
        close()
        if (!isOn) app.moveToCategory(ids, category)
      },
      leadingIcon = { CategoryDot(category.colour, size = 14.dp) },
      trailingIcon = { if (isOn) Icon(painterResource(R.drawable.ic_check), stringResource(R.string.on), tint = MaterialTheme.colorScheme.primary) })
  }
  if (categories.isNotEmpty()) MenuLine()
  val isNone = now == setOf<String?>(null)
  MenuItem(R.drawable.ic_close, stringResource(R.string.no_category), isNone, isEnabled = categories.isNotEmpty()) {
    if (!isNone) haptics.select()
    close()
    if (!isNone) app.moveToCategory(ids, null)
  }
  MenuItem(R.drawable.ic_edit, stringResource(R.string.edit_categories)) {
    close()
    app.open("settings/categories")
  }
}

/** Moves one or many transfers into a category: the sheet of "Move to Category…". */
@Composable
fun CategorySheet(app: AppModel, ids: Set<String>, close: () -> Unit) {
  val transfers by app.transfers.state.collectAsStateWithLifecycle()
  val categories = categoriesOf(app)
  val haptics = LocalHaptics.current
  val chosen = transfers.torrents.filter { it.id in ids }
  if (chosen.isEmpty()) return close()
  val now = current(chosen, categories)
  // Moving them is controlling them, which a server only takes from a device that may.
  val mayMove = mayMoveIntoCategories(app)
  fun choose(category: TransferCategory?) {
    haptics.select()
    app.moveToCategory(ids, category)
    close()
  }
  fun edit() {
    close()
    app.open("settings/categories")
  }
  Sheet(stringResource(R.string.move_to_category_title), close) {
    if (categories.isEmpty()) {
      Empty(stringResource(R.string.no_categories), stringResource(R.string.no_categories_detail), Modifier.fillMaxWidth(), R.drawable.ic_folder) {
        FilledTonalButton(::edit) { Text(stringResource(R.string.edit_categories)) }
      }
      return@Sheet
    }
    Group(footer = stringResource(R.string.category_move_note)) {
      categories.forEach { category ->
        row {
          val isOn = now == setOf(category.id)
          Row(
            category.name, Modifier.clickable(mayMove, role = Role.RadioButton) { choose(category) }.semantics { selected = isOn }, placeSummary(app, category),
            isEnabled = mayMove, start = { Box(Modifier.size(24.dp), Alignment.Center) { CategoryDot(category.colour, size = 14.dp) } },
          ) { if (isOn) Icon(painterResource(R.drawable.ic_check), stringResource(R.string.on), tint = MaterialTheme.colorScheme.primary) }
        }
      }
      row {
        val isOn = now == setOf<String?>(null)
        Row(
          stringResource(R.string.no_category), Modifier.clickable(mayMove, role = Role.RadioButton) { choose(null) }.semantics { selected = isOn }, icon = R.drawable.ic_close,
          isEnabled = mayMove,
        ) {
          if (isOn) Icon(painterResource(R.drawable.ic_check), stringResource(R.string.on), tint = MaterialTheme.colorScheme.primary)
        }
      }
    }
    TextButton(::edit, Modifier.align(Alignment.CenterHorizontally)) { Text(stringResource(R.string.edit_categories)) }
  }
}

// Filters

/** The categories that have transfers, with how many, for the chips above the list. The chosen one is always there. */
@Composable
fun categoryFilters(app: AppModel, torrents: List<Torrent>): List<Pair<TransferCategory, Int>> =
  categoriesOf(app).map { category -> category to torrents.count { it.category == category.id } }.filter { (category, count) -> count > 0 || app.filter == Filter.Category(category.id) }

/** A category among Material You's filter chips. Touching the chosen one shows everything again. */
@Composable
fun CategoryChip(app: AppModel, category: TransferCategory, count: Int, modifier: Modifier = Modifier) {
  val haptics = LocalHaptics.current
  val filter = Filter.Category(category.id)
  val isOn = app.filter == filter
  FilterChip(
    isOn,
    {
      haptics.select()
      app.filter = if (isOn) Filter.Kind.All else filter
    },
    { Text("${category.name}  ${Format.number(count)}", maxLines = 1, overflow = TextOverflow.Ellipsis) }, modifier, shape = MaterialTheme.shapes.large,
    leadingIcon = { CategoryDot(category.colour) })
}

// A transfer's page

/** The category of a transfer, which opens the sheet to move it. Material You's page. */
@Composable
fun CategoryLinkRow(app: AppModel, torrent: Torrent) {
  val name = torrent.category?.let { categoryName(it) }
  // Moving it is changing it, which a server only takes from a device that may.
  LinkRow(stringResource(R.string.watch_category), name ?: stringResource(R.string.none), R.drawable.ic_folder, isEnabled = LocalMayChange.current) {
    app.sheet = SheetContent.Category(setOf(torrent.id))
  }
}

/** The same with a menu, as the iPhone has it. */
@Composable
internal fun CategoryMenuLine(app: AppModel, torrent: Torrent) {
  val categories = categoriesOf(app)
  val category = categories.firstOrNull { it.id == torrent.category }
  MenuRow(stringResource(R.string.watch_category), {
    if (category != null) CategoryDot(category.colour)
    Text(
      category?.name ?: stringResource(R.string.none), Modifier.weight(1f, fill = false), textAlign = TextAlign.End, style = MaterialTheme.typography.bodyLarge, maxLines = 1,
      overflow = TextOverflow.Ellipsis)
  }, sides = 16.dp, color = MaterialTheme.colorScheme.primary) { close -> CategoryChoices(app, setOf(torrent.id), close) }
}

@StringRes
private fun stepName(step: String): Int = when (step) {
  "rename" -> R.string.step_rename
  "move" -> R.string.step_move
  "unpack" -> R.string.step_unpack
  "copyToCloud" -> R.string.step_copy
  "notify" -> R.string.step_notify
  else -> R.string.step_automation
}

/** What's under way of what the category does at the end, as words. */
@Composable
private fun stepWords(status: AfterwardsStatus): String? {
  val step = status.step ?: return null
  if (status.isWaiting) return stringResource(R.string.afterwards_waiting)
  val words = stringResource(stepName(step))
  return if (status.total > 1) words + " " + stringResource(R.string.of_amount, Format.number(status.done + 1), Format.number(status.total)) else words
}

/** What a transfer's category does now that it's finished, and what went wrong with it. Material You's page. */
@Composable
fun AfterwardsGroup(app: AppModel, torrent: Torrent) {
  val status = torrent.afterwards ?: return
  val step = stepWords(status)
  val warning = LocalStatusColors.current.warning
  val mayChange = LocalMayChange.current
  Group(Modifier.readable(), stringResource(R.string.afterwards)) {
    if (step != null) row {
      Row(step, icon = R.drawable.ic_sync, below = {
        status.progress?.let { Bar(it, MaterialTheme.colorScheme.primary, Modifier.padding(top = 8.dp), isMoving = true) }
      })
    }
    status.results.forEach { result -> row { Row(result, icon = R.drawable.ic_check_circle) } }
    status.problems.forEach { problem -> row { Row(problem, icon = R.drawable.ic_warning, iconColor = warning) } }
    if (status.problems.isNotEmpty() && status.step == null && mayChange) row {
      LinkRow(stringResource(R.string.dismiss), icon = R.drawable.ic_close) { app.swirl.categories.dismissProblems(listOf(torrent.id)) }
    }
  }
}

/** The same on a card of Swirl's own look. */
@Composable
internal fun AfterwardsCard(app: AppModel, torrent: Torrent) {
  val status = torrent.afterwards ?: return
  val step = stepWords(status)
  val mayChange = LocalMayChange.current
  InfoCard(stringResource(R.string.afterwards)) {
    if (step != null) row {
      Column(Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 12.dp), Arrangement.spacedBy(8.dp)) {
        Text(step, style = MaterialTheme.typography.bodyLarge)
        status.progress?.let { Bar(it, MaterialTheme.colorScheme.primary, isMoving = true) }
      }
    }
    status.results.forEach { result -> row { Fact(result, "") } }
    status.problems.forEach { problem -> row { ProblemLine(problem) } }
    if (status.problems.isNotEmpty() && status.step == null && mayChange) row {
      ActLine(stringResource(R.string.dismiss), MaterialTheme.colorScheme.primary, { app.swirl.categories.dismissProblems(listOf(torrent.id)) })
    }
  }
}

@Composable
private fun ProblemLine(text: String) {
  val color = LocalStatusColors.current.warning
  androidx.compose.foundation.layout.Row(Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 12.dp), Arrangement.spacedBy(12.dp)) {
    Icon(painterResource(R.drawable.ic_warning), null, Modifier.size(20.dp), color)
    Text(text, color = color, style = MaterialTheme.typography.bodyLarge)
  }
}
