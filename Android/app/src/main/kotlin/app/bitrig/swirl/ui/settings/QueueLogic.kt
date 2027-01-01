package app.bitrig.swirl.ui.settings

import app.bitrig.swirl.engine.HistoryEntry
import app.bitrig.swirl.engine.PlanAction
import app.bitrig.swirl.engine.QueueRules
import app.bitrig.swirl.engine.TimePlan
import java.time.LocalDate
import java.time.format.DateTimeParseException

// What the pages of the queue work out without drawing anything, so that it can be tested: where time plans lie in the week, the
// names of Wi-Fi networks as the engine compares them, and the history of what moved, added up by day, month, category or tracker.

/** The most the engine keeps (`QueueRules.maximumPlans`, `RunConditions.maximumNetworks`). */
const val MOST_PLANS = 100
const val MOST_NETWORKS = 50

/** One stretch of a plan on one day, in minutes after midnight. Days are 1 for Sunday to 7 for Saturday. */
data class PlanStretch(val plan: String, val day: Int, val from: Int, val to: Int)

/**
 * Where plans lie in a week. A plan that ends at or before its start goes on into the next day, so 22:00 to 6:00 on a Friday lasts until
 * Saturday morning, and the same start and end is a whole day, as the engine has it (`TimePlan`).
 */
fun stretches(plans: List<TimePlan>): List<PlanStretch> = plans.filter { it.isEnabled }.flatMap { plan ->
  val start = plan.start.coerceIn(0, 1439)
  val end = plan.end.coerceIn(0, 1440)
  plan.days.filter { it in 1..7 }.sorted().flatMap { day ->
    if (end > start) listOf(PlanStretch(plan.id, day, start, end))
    else listOfNotNull(PlanStretch(plan.id, day, start, 1440), PlanStretch(plan.id, day % 7 + 1, 0, end).takeIf { end > 0 })
  }
}

/** Whether a plan ends on the day after it starts. */
fun TimePlan.endsNextDay() = end <= start

/** What a new plan is: the alternative limits on working days during the day, as the one schedule had, until it's changed. */
fun newPlan(id: String) = TimePlan(id, days = setOf(2, 3, 4, 5, 6), start = 9 * 60, end = 17 * 60, action = PlanAction(PlanAction.Kind.alternativeSpeeds))

/** The rules with a plan in place of the one with its ID, or added at the end. */
fun QueueRules.withPlan(plan: TimePlan): QueueRules =
  if (plans.any { it.id == plan.id }) copy(plans = plans.map { if (it.id == plan.id) plan else it }) else copy(plans = (plans + plan).take(MOST_PLANS))

fun QueueRules.withoutPlan(id: String): QueueRules = copy(plans = plans.filter { it.id != id })

/** Why a plan can't be saved as it is. */
enum class PlanBlocker { NoDays, NoLimits }

fun TimePlan.blocker(): PlanBlocker? = when {
  days.none { it in 1..7 } -> PlanBlocker.NoDays
  action.kind == PlanAction.Kind.limits && action.download == null && action.upload == null -> PlanBlocker.NoLimits
  else -> null
}

/** Which days a plan is on, for its row. */
sealed interface DaysKind {
  data object Every : DaysKind
  data object Weekdays : DaysKind
  data object Weekends : DaysKind
  /** In the order of the person's own week. */
  data class Some(val days: List<Int>) : DaysKind
}

/** @param first The first day of the person's week, 1 for Sunday. */
fun daysKind(days: Set<Int>, first: Int): DaysKind = when (days.filter { it in 1..7 }.toSet()) {
  (1..7).toSet() -> DaysKind.Every
  setOf(2, 3, 4, 5, 6) -> DaysKind.Weekdays
  setOf(1, 7) -> DaysKind.Weekends
  else -> DaysKind.Some(weekOrder(first).filter { it in days })
}

/** The days of a week that begins on `first`. */
fun weekOrder(first: Int): List<Int> = (0..6).map { (first.coerceIn(1, 7) - 1 + it) % 7 + 1 }

/** "09:00", in minutes after midnight, the same for every language, for the week's chart. */
fun clock(minutes: Int): String = "%02d:%02d".format(java.util.Locale.ROOT, (minutes / 60) % 25, minutes % 60)

// Wi-Fi networks

/** A network's name as the engine compares it: without the space around it, and at most the 32 bytes a name can have. */
fun networkName(typed: String): String {
  var name = typed.trim().removeSurrounding("\"").trim()
  while (name.toByteArray(Charsets.UTF_8).size > 32) name = name.dropLast(if (name.length >= 2 && name[name.length - 1].isLowSurrogate()) 2 else 1)
  return name
}

/** The list with one more name, once, whatever its capitals, or null when there's nothing to add or no room. */
fun withNetwork(list: List<String>, typed: String): List<String>? {
  val name = networkName(typed)
  if (name.isEmpty() || list.size >= MOST_NETWORKS || list.any { it.equals(name, ignoreCase = true) }) return null
  return list + name
}

// The history of what moved

/** What's counted together. */
enum class HistoryRange(val days: Long) { Week(7), Month(30), Year(365) }

enum class HistoryGrouping { Days, Categories, Trackers }

/** What moved in one part of the chart: a day, a month, a category or a tracker. */
data class HistoryBar(val key: String, val downloaded: Long, val uploaded: Long, val finished: Int) {
  val total get() = downloaded + uploaded
}

/** The first day of a range that ends today, as the engine writes days. */
fun firstDay(range: HistoryRange, today: LocalDate): String = today.minusDays(range.days - 1).toString()

/**
 * The history added up for a chart. Days are each of the range, also those when nothing moved; a year is its twelve months ("2026-03").
 * Categories and trackers are the largest first. Rows with days that can't be read are left out.
 */
fun historyBars(entries: List<HistoryEntry>, range: HistoryRange, grouping: HistoryGrouping, today: LocalDate): List<HistoryBar> {
  val first = today.minusDays(range.days - 1)
  val inRange = entries.filter { entry -> day(entry.day)?.let { !it.isBefore(first) && !it.isAfter(today) } == true }
  fun sum(key: String, list: List<HistoryEntry>) = HistoryBar(key, list.sumOf { it.downloaded.coerceAtLeast(0) }, list.sumOf { it.uploaded.coerceAtLeast(0) }, list.sumOf { it.finished.coerceAtLeast(0) })
  return when (grouping) {
    HistoryGrouping.Days -> if (range == HistoryRange.Year) {
      val months = (11 downTo 0).map { today.minusMonths(it.toLong()).toString().take(7) }
      val byMonth = inRange.groupBy { it.day.take(7) }
      months.map { sum(it, byMonth[it].orEmpty()) }
    } else {
      val byDay = inRange.groupBy { it.day }
      (0 until range.days).map { first.plusDays(it).toString() }.map { sum(it, byDay[it].orEmpty()) }
    }
    HistoryGrouping.Categories -> inRange.groupBy { it.category }.map { (key, list) -> sum(key, list) }.sortedByDescending { it.total }
    HistoryGrouping.Trackers -> inRange.groupBy { it.tracker }.map { (key, list) -> sum(key, list) }.sortedByDescending { it.total }
  }
}

/** Everything in a range, for its totals. */
fun historyTotal(bars: List<HistoryBar>) = HistoryBar("", bars.sumOf { it.downloaded }, bars.sumOf { it.uploaded }, bars.sumOf { it.finished })

private fun day(text: String): LocalDate? = try {
  LocalDate.parse(text)
} catch (e: DateTimeParseException) {
  null
}

/** Gigabytes as they're typed for a monthly limit, as bytes, between a tenth of one and a petabyte. */
fun limitBytes(gigabytes: Double): Long = (gigabytes.coerceIn(0.1, 1_000_000.0) * 1_000_000_000).toLong()
