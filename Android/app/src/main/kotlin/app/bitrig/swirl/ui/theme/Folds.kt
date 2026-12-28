package app.bitrig.swirl.ui.theme

import android.app.Activity
import android.content.pm.PackageManager
import android.os.Build
import androidx.activity.compose.LocalActivity
import androidx.compose.foundation.layout.padding
import androidx.compose.runtime.Composable
import androidx.compose.runtime.Immutable
import androidx.compose.runtime.SideEffect
import androidx.compose.runtime.compositionLocalOf
import androidx.compose.runtime.getValue
import androidx.compose.runtime.remember
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalLayoutDirection
import androidx.compose.ui.platform.LocalView
import androidx.compose.ui.platform.LocalWindowInfo
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.LayoutDirection
import androidx.compose.ui.unit.dp
import androidx.compose.ui.window.DialogWindowProvider
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.window.layout.FoldingFeature
import androidx.window.layout.WindowInfoTracker
import app.bitrig.swirl.BuildConfig
import app.bitrig.swirl.Demo
import kotlinx.coroutines.flow.map

/**
 * A fold that runs through the window, from top to bottom if it's upright and otherwise from side to side.
 * @property start Where it begins, from the side that reading begins at, or from the top.
 * @property isHalfOpen The device stands like a laptop or is held like a book, rather than lying flat.
 * @property length How far the window reaches across the fold.
 */
@Immutable
data class Fold(val isUpright: Boolean, val start: Dp, val end: Dp, val isHalfOpen: Boolean, val length: Dp) {
  /** How much of the window it takes, which is nothing where the display itself folds. */
  val hinge get() = end - start
  /** What's left on the far side of it. */
  val after get() = length - end
}

/** The folds of the window. Most have none, a foldable has one, and one that folds twice has two. */
val LocalFolds = compositionLocalOf { emptyList<Fold>() }

/** Whether the buttons are for the left hand. Only foldables have a setting for it, and nothing else follows it. */
val LocalIsLeftHanded = compositionLocalOf { false }

/** Whether that hand is where lines end. It's about the hand and not about the language, so in Arabic the right one is where they begin. */
val isHandAtEnd: Boolean
  @Composable get() = (LocalIsLeftHanded.current && isFoldable) == (LocalLayoutDirection.current == LayoutDirection.Rtl)

/** Whether the device folds, also while its fold isn't in the window or Android hasn't said yet where it is. */
val isFoldable: Boolean
  @Composable get() {
    val context = LocalContext.current
    val hasHinge = remember(context) { Build.VERSION.SDK_INT >= 30 && context.packageManager.hasSystemFeature(PackageManager.FEATURE_SENSOR_HINGE_ANGLE) }
    return hasHinge || LocalFolds.current.isNotEmpty()
  }

/** The fold of a device that stands like a laptop. What's touched belongs below it. */
val List<Fold>.table: Fold? get() = firstOrNull { !it.isUpright && it.isHalfOpen }

/** The last fold that leaves enough for a page of its own on both sides, counted from `from`. */
fun List<Fold>.between(from: Dp, least: Dp = 320.dp): Fold? = lastOrNull { it.isUpright && it.start - from >= least && it.after >= least }

/** Whether one fold runs through the middle of a page from top to bottom. Tiles beside each other leave more room there, and are an even number. */
val List<Fold>.isInMiddle: Boolean get() = singleOrNull()?.isUpright == true

/** Keeps what stands alone in the middle off the fold of a half-open device: below the one of a laptop, and after the one of a book. */
@Composable
fun Modifier.offTheFold(): Modifier {
  val fold = LocalFolds.current.firstOrNull { it.isHalfOpen } ?: return this
  return if (fold.isUpright) padding(start = fold.end) else padding(top = fold.end)
}

/** The same for a dialog, which is a window of its own. Goes into what's in it, and gives the most room that it may take. */
@Composable
internal fun rememberDialogRoom(): Pair<Dp, Dp> {
  val fold = LocalFolds.current.firstOrNull { it.isHalfOpen }
  val window = (LocalView.current.parent as? DialogWindowProvider)?.window
  val density = LocalDensity.current
  val isMirrored = LocalLayoutDirection.current == LayoutDirection.Rtl
  SideEffect {
    val away = if (fold == null) 0 else with(density) { (fold.end + fold.after / 2 - fold.length / 2).roundToPx() }
    val attributes = window?.attributes ?: return@SideEffect
    val x = if (fold?.isUpright != true) 0 else if (isMirrored) -away else away
    val y = if (fold?.isUpright != false) 0 else away
    if (attributes.x != x || attributes.y != y) window.attributes = attributes.apply {
      this.x = x
      this.y = y
    }
  }
  return when {
    fold == null -> Dp.Infinity to Dp.Infinity
    fold.isUpright -> fold.after - 32.dp to Dp.Infinity
    else -> Dp.Infinity to fold.after - 32.dp
  }
}

@Composable
internal fun rememberFolds(): List<Fold> {
  val activity = LocalActivity.current ?: return emptyList()
  val features = rememberFeatures(activity)
  val density = LocalDensity.current
  val isMirrored = LocalLayoutDirection.current == LayoutDirection.Rtl
  val size = LocalWindowInfo.current.containerSize
  if (BuildConfig.DEBUG) Demo.fold?.let { return remember(it, size, density) { with(density) { Demo.folds(it, size.width.toDp(), size.height.toDp()) } } }
  return remember(features, density, size, isMirrored) {
    with(density) {
      features.map {
        val isUpright = it.orientation == FoldingFeature.Orientation.VERTICAL
        val length = if (isUpright) size.width else size.height
        val start = if (isUpright) it.bounds.left else it.bounds.top
        val end = if (isUpright) it.bounds.right else it.bounds.bottom
        val isTurned = isUpright && isMirrored
        Fold(isUpright, (if (isTurned) length - end else start).toDp(), (if (isTurned) length - start else end).toDp(), it.state == FoldingFeature.State.HALF_OPENED, length.toDp())
      }.sortedBy { it.start }
    }
  }
}

@Composable
private fun rememberFeatures(activity: Activity): List<FoldingFeature> {
  val features by remember(activity) {
    WindowInfoTracker.getOrCreate(activity).windowLayoutInfo(activity).map { info -> info.displayFeatures.filterIsInstance<FoldingFeature>() }
  }.collectAsStateWithLifecycle(emptyList())
  return features
}

/** The outside of a flip phone: about as wide as a phone and hardly taller than that. What isn't needed there would only cover the page. */
val isTinyWindow: Boolean
  @Composable get() {
    val size = LocalWindowInfo.current.containerSize
    return with(LocalDensity.current) { size.width.toDp() < 560.dp && size.height.toDp() < 480.dp }
  }

/** Whether the window is wider than a phone that's held upright. What floats at its end is in one row then. */
val isBroadWindow: Boolean
  @Composable get() = with(LocalDensity.current) { LocalWindowInfo.current.containerSize.width.toDp() >= 560.dp }

/** Whether there's little room from top to bottom, as on a phone on its side. */
val isLowWindow: Boolean
  @Composable get() = with(LocalDensity.current) { LocalWindowInfo.current.containerSize.height.toDp() < 480.dp }
