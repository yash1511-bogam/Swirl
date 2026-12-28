package app.bitrig.swirl

import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import app.bitrig.swirl.ui.shell.fitsInOneRow
import app.bitrig.swirl.ui.shell.foldMargin
import app.bitrig.swirl.ui.shell.mainWidth
import app.bitrig.swirl.ui.shell.overviewWidth
import app.bitrig.swirl.ui.shell.pageMargin
import app.bitrig.swirl.ui.shell.roundGap
import app.bitrig.swirl.ui.shell.rowGap
import app.bitrig.swirl.ui.shell.rowHeight
import app.bitrig.swirl.ui.shell.tabsWidth
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/** The measures of the row at the end of a wide window, in columns as wide as those of real devices. */
class BottomRowTest {
  private fun assertClose(expected: Dp, actual: Dp) = assertEquals(expected.value, actual.value, 0.05f)

  @Test fun theButtonsOfATransferFitInItsColumn() {
    // Tablets, the halves of foldables, the third of one that folds twice, and a page of its own.
    for (room in listOf(358f, 386f, 426f, 320f, 608f, 720f)) for (rounds in 3..4) {
      val main = mainWidth(room.dp, rounds)
      assertTrue("$room $rounds: $main", main + (rowHeight + rowGap) * rounds <= room.dp)
      assertTrue("$room $rounds: $main", main == rowHeight || main in 112.dp..180.dp)
    }
    assertClose(118.dp, mainWidth(358.dp, 4))
    assertEquals(180.dp, mainWidth(720.dp, 4))
    // They're at least 8 apart, and evenly so where a little is left over.
    for (room in listOf(358f, 386f, 426f, 320f, 608f, 720f)) for (rounds in 3..4) {
      val gap = roundGap(room.dp, rounds)
      val last = room.dp - mainWidth(room.dp, rounds) - rowHeight * rounds - gap * (rounds - 1)
      assertTrue("$room $rounds: $gap, $last", gap.value in 7.99f..16.01f && last.value >= gap.value - 0.05f)
    }
    assertClose(8.dp, roundGap(358.dp, 4))
    assertClose(9.5.dp, roundGap(426.dp, 4))
    assertClose(8.dp, roundGap(720.dp, 4))
    // There's no room for a word beside four others.
    assertEquals(rowHeight, mainWidth(320.dp, 4))
  }

  @Test fun theSpeedsAreNeverWiderThanTheyNeedToBe() {
    assertEquals(440.dp, overviewWidth(1_100.dp))
    assertEquals(386.dp, overviewWidth(386.dp))
    assertEquals(0.dp, overviewWidth((-20).dp))
  }

  @Test fun sectionsAndSpeedsShareTheRow() {
    assertFalse(fitsInOneRow(411.dp))
    assertFalse(fitsInOneRow(640.dp))
    assertTrue(fitsInOneRow(668.dp))
    for (window in 668..1_200) {
      val room = window.dp - pageMargin * 2 - rowHeight - rowGap
      val tabs = tabsWidth(room)
      val overview = room - rowGap - tabs
      // Each of the five sections can be touched, with 4 on both sides of them.
      assertTrue("$window: $tabs", (tabs - 8.dp) / 5 >= 48.dp)
      assertTrue("$window: $overview", overview.value in 279.95f..440.05f)
    }
  }

  @Test fun sectionsCanBeTouchedInEveryPartOfAFoldable() {
    for (part in listOf(360, 425, 426, 466)) assertTrue("$part", (part.dp - pageMargin - foldMargin - rowGap - rowHeight - 8.dp) / 5 >= 48.dp)
  }
}
