package app.bitrig.swirl

import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import app.bitrig.swirl.ui.shell.Bars
import app.bitrig.swirl.ui.shell.Place
import app.bitrig.swirl.ui.shell.Plan
import app.bitrig.swirl.ui.shell.Tabs
import app.bitrig.swirl.ui.shell.bars
import app.bitrig.swirl.ui.shell.foldMargin
import app.bitrig.swirl.ui.shell.mainWidth
import app.bitrig.swirl.ui.shell.pageMargin
import app.bitrig.swirl.ui.shell.plan
import app.bitrig.swirl.ui.shell.rowGap
import app.bitrig.swirl.ui.shell.rowHeight
import app.bitrig.swirl.ui.shell.stripRoom
import app.bitrig.swirl.ui.theme.Fold
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/** Which layout every size of window gets, however it's folded and whichever hand holds it, and that nothing in it covers anything else. */
class PlanTest {
  private data class Shape(val name: String, val width: Int, val height: Int, val fold: String, val tabs: Tabs, val hasSides: Boolean)

  private val shapes = listOf(
    Shape("phone", 411, 914, "none", Tabs.Bar, false), Shape("small phone", 360, 780, "none", Tabs.Bar, false), Shape("phone on its side", 914, 411, "none", Tabs.Row, false),
    Shape("small phone on its side", 780, 360, "none", Tabs.Row, false), Shape("outside of a tall foldable", 411, 1005, "outside", Tabs.Bar, false),
    Shape("outside of a wide foldable", 482, 752, "outside", Tabs.Bar, false), Shape("the same on its side", 752, 482, "outside", Tabs.Row, false),
    Shape("wide", 933, 704, "flat", Tabs.Strip, true), Shape("wide, book", 933, 704, "book", Tabs.Strip, true), Shape("wide, turned", 704, 933, "turned", Tabs.Row, false),
    Shape("wide, table", 704, 933, "table", Tabs.Row, true), Shape("wide, fold unknown", 933, 704, "outside", Tabs.Strip, true), Shape("wide, turned, fold unknown", 704, 933, "outside", Tabs.Row, false),
    Shape("square", 852, 883, "flat", Tabs.Strip, true), Shape("square, book", 852, 883, "book", Tabs.Strip, true), Shape("square, turned", 883, 852, "turned", Tabs.Strip, true),
    Shape("square, table", 883, 852, "table", Tabs.Row, true), Shape("small square", 750, 832, "flat", Tabs.Strip, true), Shape("small square, book", 750, 832, "book", Tabs.Strip, true),
    Shape("small square, turned", 832, 750, "turned", Tabs.Strip, true), Shape("small square, table", 832, 750, "table", Tabs.Row, true),
    Shape("folds twice", 1080, 792, "thirds", Tabs.Strip, true), Shape("folds twice, book", 1080, 792, "thirds-book", Tabs.Strip, true), Shape("folds twice, turned", 792, 1080, "thirds-turned", Tabs.Row, false),
    Shape("folds twice, table", 792, 1080, "thirds-table", Tabs.Row, true),
    Shape("flip", 411, 1005, "turned", Tabs.Bar, false), Shape("flip, table", 411, 1005, "table", Tabs.Bar, true), Shape("flip, book", 1005, 411, "book", Tabs.Strip, true),
    Shape("low flip, table", 360, 580, "table", Tabs.Bar, false),
    Shape("small tablet", 960, 600, "none", Tabs.Top, true), Shape("small tablet, upright", 600, 960, "none", Tabs.Top, false), Shape("large tablet", 1463, 914, "none", Tabs.Sidebar, true),
    Shape("large tablet, upright", 914, 1463, "none", Tabs.Top, true))

  private fun Shape.folds() = if (fold == "none" || fold == "outside") emptyList() else Demo.folds(fold, width.dp, height.dp)
  private fun Shape.plan(isHandAtEnd: Boolean, wantsSidebar: Boolean = fold == "none") = plan(width.dp, height.dp, folds(), fold != "none", isHandAtEnd, wantsSidebar)

  /** With everything that can be there or not. */
  private fun everything(check: (String, Plan, Bars, Shape, Boolean, Boolean) -> Unit) {
    for (shape in shapes) for (isHandAtEnd in listOf(true, false)) for (state in 0..7) {
      val plan = shape.plan(isHandAtEnd)
      val hasOpen = state and 4 != 0 && plan.sides != null
      val isShared = hasOpen && (plan.tabs == Tabs.Bar || plan.tabs == Tabs.Row)
      val hasSpeeds = state and 1 != 0 && !isShared
      val hasAdd = state and 2 != 0 && !isShared
      check("${shape.name}, hand at end $isHandAtEnd, $state", plan, bars(plan, isHandAtEnd, 20.dp, hasSpeeds, hasAdd, hasOpen), shape, isHandAtEnd, hasOpen)
    }
  }

  private fun close(what: String, expected: Dp, actual: Dp) = assertEquals(what, expected.value, actual.value, 0.05f)

  @Test fun everyShapeHasItsLayout() {
    for (shape in shapes) for (isHandAtEnd in listOf(true, false)) {
      val plan = shape.plan(isHandAtEnd)
      assertEquals(shape.name, shape.tabs, plan.tabs)
      assertEquals(shape.name, shape.hasSides, plan.sides != null)
    }
  }

  @Test fun theTabsOfAFoldableAreNeverAtTheTop() {
    for (width in 600..1_200 step 4) for (height in 500..1_200 step 20) for (fold in listOf("outside", "flat", "book", "turned", "table")) for (isHandAtEnd in listOf(true, false)) for (wantsSidebar in listOf(true, false)) {
      val shape = Shape("$width x $height $fold", width, height, fold, Tabs.Row, false)
      val tabs = shape.plan(isHandAtEnd, wantsSidebar).tabs
      assertTrue("${shape.name}: $tabs", tabs == Tabs.Row || tabs == Tabs.Strip || (tabs == Tabs.Bar && width < 628))
    }
  }

  @Test fun halfFoldedAlwaysHasTwoSides() {
    for (shape in shapes.filter { it.name != "low flip, table" && (it.fold.endsWith("book") || it.fold.endsWith("table")) }) for (isHandAtEnd in listOf(true, false)) {
      val sides = shape.plan(isHandAtEnd).sides ?: throw AssertionError(shape.name)
      assertTrue(shape.name, sides.isOnFold && sides.isHalfOpen)
      assertEquals(shape.name, shape.fold.endsWith("book"), sides.isUpright)
      assertTrue(shape.name, shape.folds().any { it.start == sides.first })
    }
  }

  @Test fun nothingMovesBetweenFlatAndBook() {
    for (shape in shapes.filter { it.fold == "flat" }) for (isHandAtEnd in listOf(true, false)) {
      val flat = shape.plan(isHandAtEnd)
      val book = shape.copy(fold = "book").plan(isHandAtEnd)
      assertEquals(shape.name, flat.copy(sides = flat.sides?.copy(isHalfOpen = true)), book)
      assertEquals(shape.name, bars(flat, isHandAtEnd, 20.dp, hasSpeeds = true, hasAdd = true, hasOpen = false).copy(actions = null), bars(book, isHandAtEnd, 20.dp, hasSpeeds = true, hasAdd = true, hasOpen = true).copy(actions = null))
    }
  }

  @Test fun nothingCoversAnythingElse() = everything { name, plan, bars, shape, _, hasOpen ->
    val state = name.last().digitToInt()
    val isShared = hasOpen && (plan.tabs == Tabs.Bar || plan.tabs == Tabs.Row)
    val there = listOfNotNull(
      bars.tabs?.let { "tabs" to it }, ("speeds" to bars.speeds).takeIf { state and 1 != 0 && !isShared }, ("add" to bars.add).takeIf { state and 2 != 0 && !isShared }, bars.actions?.let { "actions" to it })
    for ((what, place) in there) {
      assertTrue("$name: $what $place", place.start >= pageMargin - 0.05.dp && place.end <= plan.wide - pageMargin + 0.05.dp)
      assertTrue("$name: $what $place", place.bottom >= 20.dp && place.width >= rowHeight)
      if (what != "tabs") assertEquals("$name: $what", rowHeight, place.height)
      for ((other, second) in there) if (other != what) {
        val across = maxOf((second.start - place.end).value, (place.start - second.end).value)
        val along = maxOf((second.bottom - place.top).value, (place.bottom - second.top).value)
        assertTrue("$name: $what $place, $other $second", across >= rowGap.value - 0.05f || along >= rowGap.value - 0.05f)
      }
      // Nothing that's touched is on a fold that's upright, unless it lies flat under a row that has to be there.
      val fold = plan.sides?.takeIf { it.isOnFold && it.isUpright }?.first ?: continue
      assertTrue("$name: $what $place, fold $fold", place.end <= fold - foldMargin + 0.05.dp || place.start >= fold + foldMargin - 0.05.dp)
    }
    // All of it is on the lower half of one that stands like a laptop.
    plan.sides?.takeIf { !it.isUpright }?.let { sides -> assertTrue("$name: ${bars.top}", bars.top <= shape.height.dp - sides.first - sides.hinge - 100.dp) }
  }

  @Test fun thePagesOwnButtonIsAsWideAsATabletsPage() {
    for (shape in shapes.filter { it.tabs == Tabs.Top || it.tabs == Tabs.Sidebar }) for (isHandAtEnd in listOf(true, false)) {
      val button = bars(shape.plan(isHandAtEnd), isHandAtEnd, 20.dp, hasSpeeds = true, hasAdd = false, hasOpen = false, isMain = true).speeds
      close(shape.name, pageMargin, button.start)
      close(shape.name, shape.plan(isHandAtEnd).wide - pageMargin, button.end)
    }
  }

  @Test fun everythingInARowIsOnOneLine() = everything { name, plan, bars, _, _, _ ->
    if (plan.tabs == Tabs.Bar) return@everything
    assertEquals(name, 20.dp, bars.speeds.bottom)
    assertEquals(name, 20.dp, bars.add.bottom)
    bars.tabs?.let { assertEquals(name, 20.dp, it.bottom) }
    bars.actions?.let { assertEquals(name, 20.dp, it.bottom) }
  }

  @Test fun theHandHasTheTabsAndPause() = everything { name, plan, bars, _, isHandAtEnd, _ ->
    val edge = if (isHandAtEnd) plan.wide - pageMargin else pageMargin
    fun Place.edge() = if (isHandAtEnd) end else start
    bars.tabs?.let { close(name, edge, it.edge()) }
    // On a phone the + button is above the tabs on that side, and on a tablet at that end of the list.
    if (plan.tabs == Tabs.Bar) close(name, edge, bars.add.edge())
    if (plan.tabs == Tabs.Row || plan.tabs == Tabs.Strip) assertTrue(name, if (isHandAtEnd) bars.add.start < bars.speeds.start + bars.speeds.width else bars.add.end > bars.speeds.start)
  }

  @Test fun theOtherHandHasTheMirrorImage() {
    // Where the fold is in the middle, or there's none.
    for (shape in shapes.filter { !it.fold.startsWith("thirds") && it.fold != "none" }) {
      val right = shape.plan(true)
      val left = shape.plan(false)
      if (right.sides?.isOnFold == false || right.tabs == Tabs.Strip) continue
      val one = bars(right, true, 20.dp, hasSpeeds = true, hasAdd = true, hasOpen = false)
      val two = bars(left, false, 20.dp, hasSpeeds = true, hasAdd = true, hasOpen = false)
      for ((place, mirrored) in listOf(checkNotNull(one.tabs) to checkNotNull(two.tabs), one.speeds to two.speeds, one.add to two.add)) {
        close(shape.name, right.wide - place.end, mirrored.start)
        close(shape.name, place.width, mirrored.width)
      }
    }
  }

  @Test fun thereIsRoomForEveryButton() = everything { name, plan, bars, _, _, hasOpen ->
    bars.tabs?.let { assertTrue("$name: $it", ((if (plan.tabs == Tabs.Strip) it.height else it.width) - 8.dp) / 5 >= 48.dp) }
    if (hasOpen) checkNotNull(bars.actions).let {
      // Three round ones beside Pause at least. Checking again is in the menu, too.
      assertTrue("$name: $it", it.width >= rowHeight * 4 + rowGap * 3)
      assertTrue("$name: $it", mainWidth(it.width, 3) >= rowHeight)
    }
    if (name.last().digitToInt() and 1 != 0 && !hasOpen && plan.tabs == Tabs.Row) assertTrue("$name: ${bars.speeds}", bars.speeds.width >= 279.95.dp)
  }

  @Test fun thePagesEndBesideTheUprightBar() {
    for (shape in shapes.filter { it.tabs == Tabs.Strip }) {
      val right = shape.plan(true)
      close(shape.name, 12.dp, bars(right, true, 20.dp, hasSpeeds = true, hasAdd = true, hasOpen = true).run { checkNotNull(tabs).start - checkNotNull(actions).end })
      close(shape.name, stripRoom, right.wide - pageMargin - bars(right, true, 20.dp, hasSpeeds = true, hasAdd = true, hasOpen = true).run { checkNotNull(actions).end })
      close(shape.name, 12.dp, bars(shape.plan(false), false, 20.dp, hasSpeeds = true, hasAdd = true, hasOpen = false).run { speeds.start - checkNotNull(tabs).end }.coerceAtMost(12.dp))
    }
  }

  @Test fun insetsMoveEverythingInwards() {
    for (shape in shapes) for (isHandAtEnd in listOf(true, false)) {
      val plan = plan(shape.width.dp, shape.height.dp, shape.folds(), shape.fold != "none", isHandAtEnd, startInset = 24.dp, endInset = 32.dp)
      val bars = bars(plan, isHandAtEnd, 20.dp, hasSpeeds = true, hasAdd = true, hasOpen = false, startInset = 24.dp, endInset = 32.dp)
      for (place in listOfNotNull(bars.tabs, bars.speeds, bars.add)) assertTrue("${shape.name}: $place", place.start >= 39.95.dp && place.end <= plan.wide - 47.95.dp)
    }
  }

  @Test fun theOutsideOfAFlipPhoneHasOneRow() {
    val plan = plan(399.dp, 361.dp, emptyList(), isFoldable = true, isHandAtEnd = true)
    val bars = bars(plan, true, 20.dp, hasSpeeds = false, hasAdd = true, hasOpen = false, isTiny = true)
    assertEquals(checkNotNull(bars.tabs).bottom, bars.add.bottom)
    close("tiny", rowGap, bars.add.start - checkNotNull(bars.tabs).end)
    assertNull(plan.sides)
    assertFalse(plan.isWide)
  }
}
