package app.bitrig.swirl

import app.bitrig.swirl.engine.HistoryEntry
import app.bitrig.swirl.engine.PlanAction
import app.bitrig.swirl.engine.QueueRules
import app.bitrig.swirl.engine.TimePlan
import app.bitrig.swirl.ui.settings.DaysKind
import app.bitrig.swirl.ui.settings.HistoryBar
import app.bitrig.swirl.ui.settings.HistoryGrouping
import app.bitrig.swirl.ui.settings.HistoryRange
import app.bitrig.swirl.ui.settings.MOST_NETWORKS
import app.bitrig.swirl.ui.settings.PlanBlocker
import app.bitrig.swirl.ui.settings.PlanStretch
import app.bitrig.swirl.ui.settings.blocker
import app.bitrig.swirl.ui.settings.clock
import app.bitrig.swirl.ui.settings.daysKind
import app.bitrig.swirl.ui.settings.endsNextDay
import app.bitrig.swirl.ui.settings.firstDay
import app.bitrig.swirl.ui.settings.historyBars
import app.bitrig.swirl.ui.settings.historyTotal
import app.bitrig.swirl.ui.settings.limitBytes
import app.bitrig.swirl.ui.settings.networkName
import app.bitrig.swirl.ui.settings.newPlan
import app.bitrig.swirl.ui.settings.stretches
import app.bitrig.swirl.ui.settings.weekOrder
import app.bitrig.swirl.ui.settings.withPlan
import app.bitrig.swirl.ui.settings.withNetwork
import app.bitrig.swirl.ui.settings.withoutPlan
import java.time.LocalDate
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/** What the pages of the queue work out: where time plans lie in the week, Wi-Fi names, and the history added up for its chart. */
class QueuePagesTest {
  private val pause = PlanAction(PlanAction.Kind.pause)

  @Test fun placesAPlanOnItsDays() {
    val plan = TimePlan("P", days = setOf(2, 4), start = 9 * 60, end = 17 * 60, action = pause)
    assertEquals(listOf(PlanStretch("P", 2, 540, 1020), PlanStretch("P", 4, 540, 1020)), stretches(listOf(plan)))
  }

  @Test fun goesOnIntoTheNextDay() {
    // Friday night until Saturday morning, and Saturday night until Sunday, which is the start of the week again.
    val night = TimePlan("N", days = setOf(6, 7), start = 22 * 60, end = 6 * 60, action = pause)
    assertEquals(
      listOf(PlanStretch("N", 6, 1320, 1440), PlanStretch("N", 7, 0, 360), PlanStretch("N", 7, 1320, 1440), PlanStretch("N", 1, 0, 360)), stretches(listOf(night)))
    assertTrue(night.endsNextDay())
  }

  @Test fun takesTheSameStartAndEndAsAWholeDay() {
    assertEquals(listOf(PlanStretch("D", 3, 0, 1440)), stretches(listOf(TimePlan("D", days = setOf(3), start = 0, end = 0, action = pause))))
    assertEquals(
      listOf(PlanStretch("D", 3, 600, 1440), PlanStretch("D", 4, 0, 600)), stretches(listOf(TimePlan("D", days = setOf(3), start = 600, end = 600, action = pause))))
  }

  @Test fun leavesOutWhatIsOffOrBroken() {
    assertTrue(stretches(listOf(TimePlan("O", isEnabled = false, days = setOf(1), start = 0, end = 60, action = pause))).isEmpty())
    assertEquals(listOf(PlanStretch("B", 1, 1439, 1440)), stretches(listOf(TimePlan("B", days = setOf(0, 1, 9), start = 5_000, end = 9_000, action = pause))))
  }

  @Test fun keepsPlansInTheirPlace() {
    val first = newPlan("A")
    val rules = QueueRules().withPlan(first).withPlan(newPlan("B"))
    assertEquals(listOf("A", "B"), rules.plans.map { it.id })
    val changed = rules.withPlan(first.copy(name = "Work"))
    assertEquals(listOf("Work", ""), changed.plans.map { it.name })
    assertEquals(listOf("B"), changed.withoutPlan("A").plans.map { it.id })
    assertEquals(100, (1..150).fold(QueueRules()) { all, index -> all.withPlan(newPlan("P$index")) }.plans.size)
  }

  @Test fun saysWhyAPlanCantBeSaved() {
    assertNull(newPlan("A").blocker())
    assertEquals(PlanBlocker.NoDays, newPlan("A").copy(days = emptySet()).blocker())
    assertEquals(PlanBlocker.NoLimits, newPlan("A").copy(action = PlanAction(PlanAction.Kind.limits)).blocker())
    assertNull(newPlan("A").copy(action = PlanAction(PlanAction.Kind.limits, upload = 1024)).blocker())
  }

  @Test fun namesTheDays() {
    assertEquals(DaysKind.Every, daysKind((1..7).toSet(), 2))
    assertEquals(DaysKind.Weekdays, daysKind(setOf(2, 3, 4, 5, 6), 1))
    assertEquals(DaysKind.Weekends, daysKind(setOf(7, 1), 2))
    // In the order of the person's own week: a Monday first one has Sunday at its end.
    assertEquals(DaysKind.Some(listOf(2, 1)), daysKind(setOf(1, 2), 2))
    assertEquals(DaysKind.Some(listOf(1, 2)), daysKind(setOf(1, 2), 1))
    assertEquals(listOf(2, 3, 4, 5, 6, 7, 1), weekOrder(2))
    assertEquals(listOf(7, 1, 2, 3, 4, 5, 6), weekOrder(7))
  }

  @Test fun writesTheHoursTheSameEverywhere() {
    assertEquals("09:05", clock(545))
    assertEquals("24:00", clock(1440))
  }

  @Test fun cutsNetworkNamesAsTheEngineDoes() {
    assertEquals("Home", networkName("  \"Home\" "))
    assertEquals("a".repeat(32), networkName("a".repeat(40)))
    // A letter of more than one byte isn't cut in half.
    assertEquals("é".repeat(16), networkName("é".repeat(20)))
    assertEquals("😀".repeat(8), networkName("😀".repeat(9)))
    assertEquals("", networkName("   "))
  }

  @Test fun addsANetworkOnce() {
    assertEquals(listOf("Home", "Office"), withNetwork(listOf("Home"), " Office "))
    assertNull(withNetwork(listOf("Home"), "home"))
    assertNull(withNetwork(listOf("Home"), "  "))
    assertNull(withNetwork((1..MOST_NETWORKS).map { "N$it" }, "New"))
  }

  @Test fun addsUpTheHistoryByDay() {
    val today = LocalDate.of(2026, 3, 29)
    val entries = listOf(
      HistoryEntry("2026-03-29", "C1", "a.org", 100, 10, 1), HistoryEntry("2026-03-29", "", "b.org", 50, 5, 0), HistoryEntry("2026-03-27", "C1", "a.org", 7, 3, 2),
      // Too old for a week, from the future, and unreadable.
      HistoryEntry("2026-03-01", "C1", "a.org", 1_000, 0, 0), HistoryEntry("2026-04-01", "C1", "a.org", 1_000, 0, 0), HistoryEntry("yesterday", "", "", 1_000, 0, 0),
    )
    val week = historyBars(entries, HistoryRange.Week, HistoryGrouping.Days, today)
    assertEquals((23..29).map { "2026-03-$it" }, week.map { it.key })
    assertEquals(HistoryBar("2026-03-29", 150, 15, 1), week.last())
    assertEquals(HistoryBar("2026-03-28", 0, 0, 0), week[5])
    assertEquals(HistoryBar("", 157, 18, 3), historyTotal(week))
    assertEquals("2026-03-23", firstDay(HistoryRange.Week, today))
  }

  @Test fun addsUpAYearByMonth() {
    val today = LocalDate.of(2026, 3, 29)
    val entries = listOf(HistoryEntry("2026-03-02", downloaded = 5), HistoryEntry("2026-03-20", downloaded = 6), HistoryEntry("2025-04-30", uploaded = 9))
    val year = historyBars(entries, HistoryRange.Year, HistoryGrouping.Days, today)
    assertEquals(12, year.size)
    assertEquals("2025-04", year.first().key)
    assertEquals(HistoryBar("2026-03", 11, 0, 0), year.last())
    assertEquals(9L, year.first().uploaded)
  }

  @Test fun addsUpTheHistoryByCategoryAndTracker() {
    val today = LocalDate.of(2026, 3, 29)
    val entries = listOf(
      HistoryEntry("2026-03-29", "C1", "a.org", 10, 0, 0), HistoryEntry("2026-03-28", "C2", "a.org", 100, 0, 0), HistoryEntry("2026-03-27", "C1", "*", 5, -4, 1),
    )
    assertEquals(listOf(HistoryBar("C2", 100, 0, 0), HistoryBar("C1", 15, 0, 1)), historyBars(entries, HistoryRange.Month, HistoryGrouping.Categories, today))
    assertEquals(listOf("a.org", "*"), historyBars(entries, HistoryRange.Month, HistoryGrouping.Trackers, today).map { it.key })
  }

  @Test fun turnsGigabytesIntoALimit() {
    assertEquals(5_000_000_000, limitBytes(5.0))
    assertEquals(100_000_000L, limitBytes(0.0))
    assertFalse(limitBytes(1e12) < 0)
  }
}
