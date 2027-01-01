package app.bitrig.swirl.ui.settings

import android.text.format.DateFormat
import androidx.activity.compose.BackHandler
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.selection.toggleable
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.material3.TimePicker
import androidx.compose.material3.TimePickerDialog
import androidx.compose.material3.TimePickerDialogDefaults
import androidx.compose.material3.TimePickerDisplayMode
import androidx.compose.material3.ToggleButton
import androidx.compose.material3.ToggleButtonDefaults
import androidx.compose.material3.rememberTimePickerState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.runtime.snapshotFlow
import androidx.compose.ui.Alignment
import androidx.compose.ui.BiasAlignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.CornerRadius
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalResources
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.state.ToggleableState
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import app.bitrig.swirl.R
import app.bitrig.swirl.engine.PlanAction
import app.bitrig.swirl.engine.TimePlan
import app.bitrig.swirl.feel.LocalHaptics
import app.bitrig.swirl.system.Format
import app.bitrig.swirl.ui.AppModel
import app.bitrig.swirl.ui.detail.SpeedLimitLine
import app.bitrig.swirl.ui.feeds.TextRow
import app.bitrig.swirl.ui.parts.AlertDialog
import app.bitrig.swirl.ui.parts.ChoiceRow
import app.bitrig.swirl.ui.parts.FilledIconButton
import app.bitrig.swirl.ui.parts.Group
import app.bitrig.swirl.ui.parts.LinkRow
import app.bitrig.swirl.ui.parts.ListPage
import app.bitrig.swirl.ui.parts.Row
import app.bitrig.swirl.ui.parts.StepperRow
import app.bitrig.swirl.ui.parts.SwitchRow
import app.bitrig.swirl.ui.parts.TextButton
import app.bitrig.swirl.ui.parts.Toggle
import app.bitrig.swirl.ui.parts.TriStateCheckbox
import app.bitrig.swirl.ui.parts.canvas
import app.bitrig.swirl.ui.parts.hasLargeText
import app.bitrig.swirl.ui.parts.readable
import app.bitrig.swirl.ui.theme.LocalStatusColors
import app.bitrig.swirl.ui.theme.LocalTones
import app.bitrig.swirl.ui.theme.isMaterial
import java.text.DateFormatSymbols
import java.util.Calendar
import java.util.UUID
import kotlinx.coroutines.flow.drop

// Time plans on the Bandwidth page: several, each on some days of the week, with the alternative limits, limits of its own or a pause,
// for every transfer or the ones of some categories. The one schedule of earlier versions is the first of them.

/** The plans, the week they make, and a new one. Shown in place of the one schedule there was. */
@Composable
fun TimePlansGroup(app: AppModel) {
  val settings by app.settings.state.collectAsStateWithLifecycle()
  val plans = settings.queue.plans
  // The shown device's plans: a server's are changed only with the right to manage it, and its plans can be looked at all the same.
  val mayChange = mayChangeSettings(app)
  Column(Modifier.readable(), Arrangement.spacedBy(16.dp)) {
    Group(title = stringResource(R.string.plan_title_list), footer = stringResource(R.string.plan_note)) {
      plans.forEach { plan -> row { PlanRow(app, plan) } }
      row { LinkRow(stringResource(R.string.plan_new_dots), icon = R.drawable.ic_add, isEnabled = plans.size < MOST_PLANS && mayChange) { app.open("queue/plan/new") } }
    }
    if (plans.any { it.isEnabled }) Group(title = stringResource(R.string.plan_week)) { row { WeekChart(plans, null, Modifier.padding(horizontal = 16.dp, vertical = 12.dp)) } }
  }
}

@Composable
private fun PlanRow(app: AppModel, plan: TimePlan) {
  val haptics = LocalHaptics.current
  val title = planTitle(plan)
  Row(
    title, Modifier.clickable(role = Role.Button) { app.open("queue/plan/${plan.id}") }, planDetail(app, plan), planIcon(plan.action.kind),
    if (plan.isEnabled) planColor(plan.action.kind) else MaterialTheme.colorScheme.onSurfaceVariant,
  ) {
    Toggle(plan.isEnabled, { on ->
      haptics.switched(on)
      app.swirl.queue.change { withPlan(plan.copy(isEnabled = on)) }
    }, Modifier.semantics { contentDescription = title })
  }
}

@Composable
fun planTitle(plan: TimePlan): String = plan.name.trim().ifEmpty { null } ?: when (plan.action.kind) {
  PlanAction.Kind.alternativeSpeeds -> stringResource(R.string.alternative_limits)
  PlanAction.Kind.pause -> stringResource(R.string.plan_says_pause)
  PlanAction.Kind.limits -> limitWords(plan.action).ifEmpty { stringResource(R.string.plan_action_limits) }
}

private fun limitWords(action: PlanAction) =
  listOfNotNull(action.download?.let { "↓ " + Format.rate(it.toDouble()) }, action.upload?.let { "↑ " + Format.rate(it.toDouble()) }).joinToString("  ")

/**
 * The categories that the time plans name, of the device that's shown: while a server is, its plans and its categories are both the server's
 *, as the settings have them.
 */
@Composable
private fun ownCategories(app: AppModel) = app.settings.state.collectAsStateWithLifecycle().value.categories.categories

/** Its days, its times and its categories. */
@Composable
private fun planDetail(app: AppModel, plan: TimePlan): String {
  val categories = ownCategories(app)
  val names = plan.categories.mapNotNull { id -> categories.firstOrNull { it.id == id }?.name?.ifBlank { null } }
  return listOfNotNull(
    daysWords(plan.days), "${time(plan.start)}–${time(plan.end)}", limitWords(plan.action).ifEmpty { null }.takeIf { plan.name.isNotBlank() }, names.joinToString(", ").ifEmpty { null },
  ).joinToString(" · ")
}

@Composable
private fun daysWords(days: Set<Int>): String {
  val locale = LocalResources.current.configuration.locales[0]
  val symbols = remember(locale) { DateFormatSymbols.getInstance(locale) }
  return when (val kind = daysKind(days, Calendar.getInstance(locale).firstDayOfWeek)) {
    DaysKind.Every -> stringResource(R.string.every_day)
    DaysKind.Weekdays -> stringResource(R.string.plan_weekdays)
    DaysKind.Weekends -> stringResource(R.string.plan_weekends)
    is DaysKind.Some -> kind.days.joinToString(", ") { symbols.shortWeekdays[it] }
  }
}

/** A time of day in the person's own way, 24 hours or not. */
@Composable
private fun time(minutes: Int): String {
  val context = LocalContext.current
  val calendar = Calendar.getInstance().apply {
    // A day without a change to summer time, so that 02:30 isn't shown as 03:30 on the day the clocks go forward.
    set(2001, Calendar.JANUARY, 15)
    set(Calendar.HOUR_OF_DAY, (minutes / 60) % 24)
    set(Calendar.MINUTE, minutes % 60)
  }
  return DateFormat.getTimeFormat(context).format(calendar.time)
}

private fun planIcon(kind: PlanAction.Kind) = when (kind) {
  PlanAction.Kind.alternativeSpeeds -> R.drawable.ic_turtle
  PlanAction.Kind.limits -> R.drawable.ic_speed
  PlanAction.Kind.pause -> R.drawable.ic_pause_circle
}

/** The accent for the alternative limits, purple for limits of its own and orange for a pause, in the week's chart too. */
@Composable
private fun planColor(kind: PlanAction.Kind): Color = when (kind) {
  PlanAction.Kind.alternativeSpeeds -> MaterialTheme.colorScheme.primary
  PlanAction.Kind.limits -> LocalStatusColors.current.checking
  PlanAction.Kind.pause -> LocalStatusColors.current.warning
}

// The week

/**
 * The week with every plan that's on, a row for each day in the order of the person's week, with the hours below and now as a line.
 * @param highlighted The plan that's being edited, which the others give way to.
 */
@Composable
fun WeekChart(plans: List<TimePlan>, highlighted: String?, modifier: Modifier = Modifier) {
  val locale = LocalResources.current.configuration.locales[0]
  val symbols = remember(locale) { DateFormatSymbols.getInstance(locale) }
  val days = weekOrder(Calendar.getInstance(locale).firstDayOfWeek)
  val shown = stretches(plans)
  val colors = mapOf(
    PlanAction.Kind.alternativeSpeeds to planColor(PlanAction.Kind.alternativeSpeeds), PlanAction.Kind.limits to planColor(PlanAction.Kind.limits),
    PlanAction.Kind.pause to planColor(PlanAction.Kind.pause))
  val kinds = plans.associate { it.id to it.action.kind }
  val track = LocalTones.current.well
  val now = LocalStatusColors.current.error
  val today = Calendar.getInstance()
  val nowDay = today.get(Calendar.DAY_OF_WEEK)
  val nowMinute = today.get(Calendar.HOUR_OF_DAY) * 60 + today.get(Calendar.MINUTE)
  val labelWidth = if (hasLargeText) 72.dp else 44.dp
  // For those who can't see it: each day with what applies when.
  val titles = plans.associate { it.id to planTitle(it) }
  val nothing = stringResource(R.string.plan_nothing)
  val description = days.joinToString("\n") { day ->
    val parts = shown.filter { it.day == day }.sortedBy { it.from }.map { "${titles[it.plan]} ${clock(it.from)}–${clock(it.to)}" }
    symbols.weekdays[day] + ": " + parts.joinToString(", ").ifEmpty { nothing }
  }
  Column(modifier.fillMaxWidth().clearAndSetSemantics { contentDescription = description }, Arrangement.spacedBy(6.dp)) {
    days.forEach { day ->
      Row(verticalAlignment = Alignment.CenterVertically) {
        Text(
          symbols.shortWeekdays[day], Modifier.width(labelWidth), if (day == nowDay) MaterialTheme.colorScheme.onSurface else MaterialTheme.colorScheme.onSurfaceVariant,
          style = MaterialTheme.typography.labelMedium, maxLines = 1)
        Canvas(Modifier.weight(1f).height(20.dp)) {
          val radius = CornerRadius(size.height / 2)
          drawRoundRect(track, cornerRadius = radius)
          shown.filter { it.day == day }.forEach { stretch ->
            val color = colors[kinds[stretch.plan]] ?: track
            val alpha = if (highlighted == null || highlighted == stretch.plan) 0.9f else 0.3f
            val x = size.width * stretch.from / 1440f
            val width = (size.width * (stretch.to - stretch.from) / 1440f).coerceAtLeast(2.dp.toPx())
            drawRoundRect(color.copy(alpha = alpha), Offset(x, 0f), Size(width, size.height), radius)
          }
          if (day == nowDay) {
            val x = size.width * nowMinute / 1440f
            drawLine(now, Offset(x, -2.dp.toPx()), Offset(x, size.height + 2.dp.toPx()), 2.dp.toPx())
          }
        }
      }
    }
    // The hours under the tracks.
    Row {
      Box(Modifier.width(labelWidth))
      Box(Modifier.weight(1f).heightIn(min = 16.dp)) {
        listOf(0, 6, 12, 18, 24).forEach { hour ->
          Text(
            clock(hour * 60).take(2), Modifier.align(BiasAlignment(hour / 12f - 1f, 0f)), MaterialTheme.colorScheme.onSurfaceVariant,
            style = MaterialTheme.typography.labelSmall.copy(fontFeatureSettings = "tnum"))
        }
      }
    }
  }
}

// One plan

/** One time plan on a page of its own: "queue/plan/<id>", or "queue/plan/new". It's saved with the button at the top. */
@Composable
fun TimePlanEditor(app: AppModel, id: String, back: () -> Unit) {
  val settings by app.settings.state.collectAsStateWithLifecycle()
  val haptics = LocalHaptics.current
  val categories = ownCategories(app)
  val newID = remember { UUID.randomUUID().toString().uppercase() }
  val saved = settings.queue.plans.firstOrNull { it.id == id }
  val first = remember(id) { saved ?: newPlan(if (id == "new") newID else id) }
  var draft by remember(id) { mutableStateOf(first) }
  var isLeaving by remember { mutableStateOf(false) }
  var isDeleting by remember { mutableStateOf(false) }
  val blocker = draft.blocker()
  val hasEdits = draft != first
  // A server's plan is only saved or deleted with the right to manage it; the page says so at its top.
  val mayChange = mayChangeSettings(app)
  val whose = whoseSettingsWords(app, mayChange)
  fun leave() {
    if (hasEdits && mayChange) isLeaving = true else back()
  }
  BackHandler(hasEdits && mayChange, ::leave)
  fun save() {
    if (blocker != null || !mayChange) return
    app.swirl.queue.change { withPlan(draft.copy(name = draft.name.trim().take(200))) }
    haptics.success()
    back()
  }
  val action = draft.action
  ListPage(
    draft.name.trim().ifEmpty { null } ?: stringResource(if (saved == null) R.string.plan_new else R.string.plan_one), ::leave,
    actions = { FilledIconButton(::save, enabled = mayChange && blocker == null && (saved == null || hasEdits)) { Icon(painterResource(R.drawable.ic_check), stringResource(R.string.save)) } },
  ) {
    serverSettingsNote(whose)
    item("name") {
      Group(Modifier.readable()) {
        row { TextRow(stringResource(R.string.name), draft.name, { draft = draft.copy(name = it.take(200)) }, planTitle(draft.copy(name = ""))) }
        row { SwitchRow(stringResource(R.string.plan_enabled), draft.isEnabled) { draft = draft.copy(isEnabled = it) } }
      }
    }
    item("when") {
      Group(Modifier.readable(), footer = if (blocker == PlanBlocker.NoDays) stringResource(R.string.plan_no_days) else stringResource(R.string.plan_next_day).takeIf { draft.endsNextDay() }) {
        row { DaysPicker(draft.days) { draft = draft.copy(days = it) } }
        row { ClockRow(stringResource(R.string.from), draft.start) { draft = draft.copy(start = it) } }
        row { ClockRow(stringResource(R.string.to), draft.end) { draft = draft.copy(end = it) } }
      }
    }
    item("what") {
      val defaults = settings
      Group(Modifier.readable(), stringResource(R.string.plan_action), if (blocker == PlanBlocker.NoLimits) stringResource(R.string.plan_no_limits) else null) {
        row {
          ChoiceRow(stringResource(R.string.plan_action), PlanAction.Kind.entries, action.kind, { kindName(it) }, icon = planIcon(action.kind)) { kind ->
            draft = draft.copy(action = when (kind) {
              PlanAction.Kind.limits -> PlanAction(kind, action.download ?: defaults.alternativeDownloadLimit * 1024, action.upload)
              else -> PlanAction(kind)
            })
          }
        }
        if (action.kind == PlanAction.Kind.limits) {
          row {
            SwitchRow(stringResource(R.string.limit_download_speed), action.download != null, icon = R.drawable.ic_arrow_circle_down) { on ->
              draft = draft.copy(action = action.copy(download = if (on) defaults.alternativeDownloadLimit * 1024 else null))
            }
          }
          action.download?.let { limit -> row { PlanSpeedRow(stringResource(R.string.download), limit / 1024, 100) { draft = draft.copy(action = action.copy(download = it * 1024)) } } }
          row {
            SwitchRow(stringResource(R.string.limit_upload_speed), action.upload != null, icon = R.drawable.ic_arrow_circle_up) { on ->
              draft = draft.copy(action = action.copy(upload = if (on) defaults.alternativeUploadLimit * 1024 else null))
            }
          }
          action.upload?.let { limit -> row { PlanSpeedRow(stringResource(R.string.upload), limit / 1024, 50) { draft = draft.copy(action = action.copy(upload = it * 1024)) } } }
        }
      }
    }
    if (categories.isNotEmpty() || draft.categories.isNotEmpty()) item("for") {
      Group(Modifier.readable()) {
        row {
          ChoiceRow(stringResource(R.string.plan_for), listOf(false, true), draft.categories.isNotEmpty(), {
            stringResource(if (it) R.string.plan_only_categories else R.string.all_transfers)
          }, icon = R.drawable.ic_label, isEnabled = categories.isNotEmpty()) { only ->
            draft = draft.copy(categories = if (only) listOfNotNull(categories.firstOrNull()?.id) else emptyList())
          }
        }
        if (draft.categories.isNotEmpty()) categories.forEach { category ->
          row {
            val isOn = category.id in draft.categories
            Row(category.name, Modifier.toggleable(isOn, role = Role.Checkbox) { on ->
              haptics.switched(on)
              val chosen = if (on) draft.categories + category.id else draft.categories - category.id
              // With none left, it's for every transfer again, as an empty list says.
              draft = draft.copy(categories = chosen.distinct())
            }) { TriStateCheckbox(if (isOn) ToggleableState.On else ToggleableState.Off, null) }
          }
        }
      }
    }
    item("week") {
      val plans = settings.queue.plans.filter { it.id != draft.id } + draft.copy(isEnabled = true)
      Group(Modifier.readable(), stringResource(R.string.plan_week)) { row { WeekChart(plans, draft.id, Modifier.padding(horizontal = 16.dp, vertical = 12.dp)) } }
    }
    if (saved != null) item("delete") {
      Group(Modifier.readable()) {
        row { LinkRow(stringResource(R.string.plan_delete), icon = R.drawable.ic_delete, isEnabled = mayChange, iconColor = MaterialTheme.colorScheme.error) { isDeleting = true } }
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
          app.swirl.queue.change { withoutPlan(id) }
          back()
        }) { Text(stringResource(R.string.delete), color = MaterialTheme.colorScheme.error) }
      },
      dismissButton = { TextButton({ isDeleting = false }) { Text(stringResource(R.string.cancel)) } },
      title = { Text(stringResource(R.string.plan_delete_title)) })
  }
}

@Composable
private fun kindName(kind: PlanAction.Kind) = stringResource(
  when (kind) {
    PlanAction.Kind.alternativeSpeeds -> R.string.alternative_limits
    PlanAction.Kind.limits -> R.string.plan_action_limits
    PlanAction.Kind.pause -> R.string.pause
  })

@Composable
private fun PlanSpeedRow(title: String, value: Int, step: Int, change: (Int) -> Unit) =
  if (isMaterial) StepperRow(title, value.coerceAtLeast(1), 1..1_000_000, step, stringResource(R.string.kbps_unit), change = change) else SpeedLimitLine(title, value.coerceAtLeast(1), 20.dp, change)

/** The seven days, in the order of the person's own week. */
@Composable
private fun DaysPicker(days: Set<Int>, change: (Set<Int>) -> Unit) {
  val haptics = LocalHaptics.current
  val locale = LocalResources.current.configuration.locales[0]
  val names = remember(locale) { DateFormatSymbols.getInstance(locale) }
  Row(stringResource(R.string.days), below = {
    Row(Modifier.fillMaxWidth().padding(top = 8.dp), Arrangement.spacedBy(4.dp)) {
      weekOrder(Calendar.getInstance(locale).firstDayOfWeek).forEach { day ->
        ToggleButton(
          day in days,
          {
            haptics.switched(it)
            change(if (it) days + day else days - day)
          },
          Modifier.weight(1f).heightIn(min = 48.dp).semantics { contentDescription = names.weekdays[day] }, colors = ToggleButtonDefaults.colors(containerColor = canvas),
          contentPadding = PaddingValues(0.dp),
        ) { Text(names.shortWeekdays[day].take(2), maxLines = 1) }
      }
    }
  })
}

/** A time of day that opens the system's clock to change it. */
@Composable
private fun ClockRow(title: String, minutes: Int, change: (Int) -> Unit) {
  var isOpen by remember { mutableStateOf(false) }
  val shown = time(minutes)
  Row(title, Modifier.clickable(role = Role.Button) { isOpen = true }) { Text(shown, color = MaterialTheme.colorScheme.primary, style = MaterialTheme.typography.titleMedium) }
  if (!isOpen) return
  val state = rememberTimePickerState((minutes / 60) % 24, minutes % 60)
  val haptics = LocalHaptics.current
  LaunchedEffect(state) { snapshotFlow { state.hour to state.minute }.drop(1).collect { haptics.step() } }
  TimePickerDialog(
    { isOpen = false },
    {
      TextButton({
        isOpen = false
        change(state.hour * 60 + state.minute)
      }) { Text(stringResource(R.string.ok)) }
    },
    { TimePickerDialogDefaults.Title(TimePickerDisplayMode.Picker) }, dismissButton = { TextButton({ isOpen = false }) { Text(stringResource(R.string.cancel)) } }) { TimePicker(state) }
}
