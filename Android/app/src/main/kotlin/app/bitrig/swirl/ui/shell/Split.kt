package app.bitrig.swirl.ui.shell

import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.WindowInsetsSides
import androidx.compose.foundation.layout.consumeWindowInsets
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.only
import androidx.compose.foundation.layout.safeDrawing
import androidx.compose.material3.Scaffold
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.compositionLocalOf
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clipToBounds
import androidx.compose.ui.layout.Layout
import androidx.compose.ui.unit.Constraints
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.coerceAtMost
import androidx.compose.ui.unit.dp
import app.bitrig.swirl.feel.mix
import app.bitrig.swirl.ui.parts.LocalFloatingSpace
import app.bitrig.swirl.ui.parts.canvas
import app.bitrig.swirl.ui.theme.LocalFolds
import app.bitrig.swirl.ui.theme.isInMiddle
import kotlin.math.roundToInt

/** The fold that runs through a page. It has something for each side of it then, so that nothing is on the fold. */
val LocalSides = compositionLocalOf<Sides?> { null }

/** Whether this is on one side of a fold, which it doesn't have to care about any more. */
val LocalIsOnSide = compositionLocalOf { false }

/** Whether a page lies across one fold from top to bottom. What's beside each other leaves more room there. */
val isOverFold: Boolean @Composable get() = LocalFolds.current.isInMiddle && !LocalIsOnSide.current

/** From a fold that lies across to what's above and below it. */
private val acrossMargin = 8.dp

/** A page on both sides of the fold that runs through it, or as it is where there's none. */
@Composable
fun Split(second: @Composable () -> Unit, first: @Composable () -> Unit) = Split(LocalSides.current, second, first = first)

/**
 * Two pages beside each other, or one above the other. The first one stays the same one when the second comes or goes, or when the device
 * is turned, so it keeps everything it has.
 * @param part How far the second one has come in, from 0 to 1.
 */
@Composable
fun Split(sides: Sides?, second: (@Composable () -> Unit)?, modifier: Modifier = Modifier, part: () -> Float = { 1f }, first: @Composable () -> Unit) {
  val isSplit = sides != null && second != null
  val isUpright = sides?.isUpright != false
  val away = if (sides?.isOnFold != true) 0.dp else if (isUpright) foldMargin - pageMargin else acrossMargin
  val isOnFold = isSplit && sides.isOnFold
  val space = LocalFloatingSpace.current
  Layout(
    {
      // The row at the end is under the first of two that are beside each other, and under the lower one otherwise.
      Side(isOnFold, if (isSplit) (if (isUpright) WindowInsetsSides.End else WindowInsetsSides.Bottom) else null, if (isSplit && !isUpright) 0.dp else space, first)
      if (second != null && sides != null) Side(isOnFold, if (isUpright) WindowInsetsSides.Start else WindowInsetsSides.Top, if (isUpright) 0.dp else space, second)
    }, modifier.fillMaxSize().clipToBounds(),
  ) { measurables, constraints ->
    val width = constraints.maxWidth
    val height = constraints.maxHeight
    if (sides == null || measurables.size < 2) {
      val whole = measurables.first().measure(constraints)
      return@Layout layout(width, height) { whole.place(0, 0) }
    }
    val length = if (sides.isUpright) width else height
    val gap = away.roundToPx()
    val fold = sides.first.roundToPx().coerceIn(0, length)
    val behind = (fold + sides.hinge.roundToPx() + gap).coerceAtMost(length)
    fun room(size: Int) = size.coerceAtLeast(0).let { if (sides.isUpright) Constraints.fixed(it, height) else Constraints.fixed(width, it) }
    // While it comes in, the first one makes room for it.
    val out = mix((length - fold).toFloat(), 0f, part().coerceIn(0f, 1f)).roundToInt()
    val one = measurables[0].measure(room(fold - gap + out))
    val two = measurables[1].measure(room(length - behind))
    layout(width, height) {
      one.place(0, 0)
      if (sides.isUpright) two.placeRelative(behind + out, 0) else two.place(0, behind + out)
    }
  }
}

@Composable
private fun Side(isOnFold: Boolean, inner: WindowInsetsSides?, space: Dp, content: @Composable () -> Unit) {
  // What's at the other edge of the window is no matter here.
  val insets = if (inner == null) WindowInsets(0, 0, 0, 0) else WindowInsets.safeDrawing.only(inner)
  Box(Modifier.consumeWindowInsets(insets).clipToBounds()) {
    CompositionLocalProvider(LocalFloatingSpace provides space, LocalIsOnSide provides (isOnFold || LocalIsOnSide.current)) { content() }
    // What scrolls fades at the fold below it rather than being cut.
    if (isOnFold && inner == WindowInsetsSides.Bottom) SoftEdge(0.dp, Modifier.align(Alignment.BottomCenter))
  }
}

/** What's on the second side of a page. It has no title, so it begins where the first one's does. */
@Composable
fun SidePage(content: @Composable (PaddingValues) -> Unit) = Scaffold(containerColor = canvas, contentWindowInsets = WindowInsets.safeDrawing, content = content)

/** Between the upper edge of a page without a title and the first thing on it. */
val sideTop = 8.dp
