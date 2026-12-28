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
import androidx.compose.ui.unit.Density
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.TextUnit
import androidx.compose.ui.unit.dp
import app.bitrig.swirl.ui.theme.isHandAtEnd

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
internal val overviewMost = 440.dp
private val mainLeast = 112.dp
private val mainMost = 180.dp
/** Five sections with nothing but their icons, and with what's comfortable. */
private val tabsLeast = 248.dp
internal val tabsWell = 420.dp

/** How wide the bar with the speeds is where it has this much room. */
fun overviewWidth(room: Dp): Dp = room.coerceIn(0.dp, overviewMost)

/** Whether the sections, the speeds and the + button fit beside each other in a window that's this wide. The names of the sections make way before the speeds do. */
fun fitsInOneRow(window: Dp): Boolean = window >= pageMargin * 2 + tabsLeast + rowGap + overviewLeast + rowGap + rowHeight

/** How much the sections get of the room that they share with the speeds. */
fun tabsWidth(room: Dp): Dp = room - rowGap - (room - rowGap - tabsWell).coerceIn(overviewLeast, overviewMost)

/** The same beside the buttons of a transfer, which are round where there's no room for more. */
fun tabsBesideActions(room: Dp): Dp = (room - rowGap - mainLeast - (rowHeight + rowGap) * 4).coerceIn(tabsLeast, tabsWell)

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

/** How many round buttons fit beside a main one that's round, too. */
fun roundsThatFit(room: Dp, rounds: Int): Int = ((room - rowHeight) / (rowHeight + rowGap)).toInt().coerceIn(0, rounds)

/**
 * What can be done with a transfer, in one row from edge to edge: the main one at the side of the hand, and the round ones together at the other.
 * @param all The round ones, from the main one on, with the one that removes as far from the thumb as it can be.
 * @param spare The one that's left out where there isn't room for all of them.
 */
@Composable
fun ActionRow(all: List<@Composable () -> Unit>, spare: Int, modifier: Modifier, main: @Composable (Modifier, Dp) -> Unit) {
  val isTurned = isHandAtEnd
  BoxWithConstraints(modifier.fillMaxWidth().height(rowHeight)) {
    val rounds = if (roundsThatFit(maxWidth, all.size) < all.size) all.filterIndexed { index, _ -> index != spare } else all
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
internal fun fitsWords(words: List<String>, style: TextStyle, least: TextUnit, room: Dp, density: Density = LocalDensity.current): Boolean {
  val measurer = rememberTextMeasurer()
  val most = with(density) { room.toPx() }
  return words.all { measurer.measure(it, style.copy(fontSize = least), softWrap = false, maxLines = 1, density = density).size.width <= most }
}
