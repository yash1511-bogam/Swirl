package app.bitrig.swirl.ui.shell

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.width
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.rememberTextMeasurer
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.TextUnit
import androidx.compose.ui.unit.dp

// What's at the bottom of a wide window stands in one row: everything is as tall, on the same line, and as far from the edge. Nothing floats above it.
// The iPhone, the iPad and the Mac have the same measures.

val rowHeight = 52.dp
/** Between neighbours in the row. */
val rowGap = 8.dp
/** From the edge of the display or of a column to what's in it. */
val pageMargin = 16.dp
/** The same beside a fold, where nothing should be touched. */
val foldMargin = 24.dp

private val overviewLeast = 280.dp
private val overviewMost = 440.dp
private val mainLeast = 112.dp
private val mainMost = 180.dp
/** Five sections with their names under them, and what's comfortable. */
private val tabsLeast = 288.dp
private val tabsWell = 420.dp

/** How wide the bar with the speeds is where it has this much room. */
fun overviewWidth(room: Dp): Dp = room.coerceIn(0.dp, overviewMost)

/** Whether the sections, the speeds and the + button fit beside each other in a window that's this wide. */
fun fitsInOneRow(window: Dp): Boolean = window >= pageMargin * 2 + tabsLeast + rowGap + overviewLeast + rowGap + rowHeight

/** How much the sections get of the room that they share with the speeds. */
fun tabsWidth(room: Dp): Dp = room - rowGap - (room - rowGap - tabsWell).coerceIn(overviewLeast, overviewMost)

/** How wide Pause is beside this many round buttons. Where there's no room for a word, it's round like them. */
fun mainWidth(room: Dp, rounds: Int): Dp {
  val left = room - (rowHeight + rowGap) * rounds
  return if (left < mainLeast) rowHeight else left.coerceAtMost(mainMost)
}

/** How far the round buttons are from each other. */
fun roundGap(room: Dp, rounds: Int): Dp {
  val even = (room - mainWidth(room, rounds) - rowHeight * rounds) / rounds
  return if (even <= rowGap * 2) even else rowGap
}

/**
 * What can be done with a transfer, in one row from edge to edge: the main one at one end, and the round ones together at the other.
 * @param rounds The round ones, in the order of reading, with the one that removes at the end.
 * @param isTurned Whether the main one is at the end, under the thumb of the hand that holds a tablet or a foldable there, and removing as far from it as it can be.
 */
@Composable
fun ActionRow(rounds: List<@Composable () -> Unit>, isTurned: Boolean, modifier: Modifier, main: @Composable (Modifier, Dp) -> Unit) {
  BoxWithConstraints(modifier.fillMaxWidth().height(rowHeight)) {
    val wide = mainWidth(maxWidth, rounds.size)
    val place = Modifier.width(wide).height(rowHeight)
    // A little that's left over is shared between all of them, so that they stay evenly apart. More of it goes between the two ends.
    val gap = roundGap(maxWidth, rounds.size)
    Row(Modifier.fillMaxWidth(), Arrangement.SpaceBetween, Alignment.CenterVertically) {
      if (!isTurned) main(place, wide)
      Row(horizontalArrangement = Arrangement.spacedBy(gap)) { (if (isTurned) rounds.asReversed() else rounds).forEach { it() } }
      if (isTurned) main(place, wide)
    }
  }
}

/** Whether all of these words can be read in this much room, each by itself. A word that would be cut or tiny is better left to its icon. */
@Composable
internal fun fitsWords(words: List<String>, style: TextStyle, least: TextUnit, room: Dp): Boolean {
  val measurer = rememberTextMeasurer()
  val most = with(LocalDensity.current) { room.toPx() }
  return words.all { measurer.measure(it, style.copy(fontSize = least), softWrap = false, maxLines = 1).size.width <= most }
}
