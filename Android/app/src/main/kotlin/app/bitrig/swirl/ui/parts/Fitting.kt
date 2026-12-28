package app.bitrig.swirl.ui.parts

import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.layout.Layout
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.rememberTextMeasurer
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Constraints
import androidx.compose.ui.unit.Dp

/**
 * One line that says as much as there's room for. What matters least is left out, rather than cutting a number or a word.
 * @param choices The same in fewer and fewer words. The first one is what's read out.
 */
@Composable
fun FittingText(choices: List<String>, modifier: Modifier, color: Color, style: TextStyle) = Layout(
  { choices.forEachIndexed { index, words -> Text(words, if (index == 0) Modifier else Modifier.clearAndSetSemantics {}, color, style = style, maxLines = 1, overflow = TextOverflow.Ellipsis) } }, modifier,
) { measurables, constraints ->
  val chosen = measurables.firstOrNull { it.maxIntrinsicWidth(Constraints.Infinity) <= constraints.maxWidth } ?: measurables.last()
  val placeable = chosen.measure(constraints.copy(minWidth = 0, minHeight = 0))
  layout(placeable.width.coerceIn(constraints.minWidth, constraints.maxWidth), placeable.height) { placeable.placeRelative(0, 0) }
}

/** How many lines the longest of these titles needs, so that all cards can have as many and stay equally tall. */
@Composable
fun titleLines(titles: List<String>, style: TextStyle, room: Dp, most: Int): Int {
  val measurer = rememberTextMeasurer()
  val width = with(LocalDensity.current) { room.roundToPx() }.coerceAtLeast(1)
  return titles.maxOfOrNull { measurer.measure(it, style, maxLines = most, constraints = Constraints(maxWidth = width)).lineCount } ?: 1
}
