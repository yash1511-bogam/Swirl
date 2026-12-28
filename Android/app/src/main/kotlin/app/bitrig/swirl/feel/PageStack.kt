package app.bitrig.swirl.feel

import androidx.activity.compose.PredictiveBackHandler
import androidx.compose.animation.core.Animatable
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.MaterialTheme
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.mutableStateListOf
import androidx.compose.runtime.mutableStateMapOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.saveable.rememberSaveableStateHolder
import androidx.compose.runtime.setValue
import androidx.compose.runtime.staticCompositionLocalOf
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.drawBehind
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Rect
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.GraphicsLayerScope
import androidx.compose.ui.graphics.Shape
import androidx.compose.ui.graphics.TransformOrigin
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.layout.boundsInRoot
import androidx.compose.ui.layout.onGloballyPositioned
import androidx.compose.ui.layout.positionInRoot
import androidx.compose.ui.platform.LocalLayoutDirection
import androidx.compose.ui.unit.Density
import androidx.compose.ui.unit.LayoutDirection
import androidx.compose.ui.unit.dp
import kotlinx.coroutines.CancellationException

/** Where the cards are that open into pages, so that a page grows out of its card and goes back into it. */
class Origins {
  internal val bounds = mutableMapOf<String, Rect>()
  /** The card whose page is open. It isn't drawn meanwhile, because it is the page. */
  internal val open = mutableStateMapOf<String, Boolean>()
}

val LocalOrigins = staticCompositionLocalOf { Origins() }

/** Marks a card that the page called `name` grows out of. */
@Composable
fun Modifier.opensInto(name: String): Modifier {
  val origins = LocalOrigins.current
  return onGloballyPositioned { origins.bounds[name] = it.boundsInRoot() }
    .graphicsLayer { alpha = if (origins.open[name] == true) 0f else 1f }
}

private class Page(val name: String, val origin: Rect?) {
  val shown = Animatable(0f)
  /** How far the back gesture has gone, and where the finger is. */
  var pull by mutableFloatStateOf(0f)
  var finger by mutableFloatStateOf(0f)
  var isFromLeft by mutableStateOf(true)
  var isLeaving by mutableStateOf(false)
}

/**
 * Pages on top of what's below, each grown from its card or slid in from the side. The back gesture holds the
 * page: it shrinks and moves with the finger, and from there either goes back to its card or springs open.
 * @param names The open pages, the last one on top.
 * @param elsewhere The page that's shown beside these from now on. It's gone from here at once, so that it can take everything it has along.
 */
@Composable
fun PageStack(names: List<String>, elsewhere: String?, onBack: () -> Unit, modifier: Modifier = Modifier, isBackEnabled: Boolean = true, below: @Composable () -> Unit, page: @Composable (String) -> Unit) {
  val origins = LocalOrigins.current
  val reduceMotion = LocalReduceMotion.current
  val pages = remember { mutableStateListOf<Page>().apply { names.forEach { add(Page(it, null).also { page -> page.shown.updateBounds(null, null) }) } } }
  val isFirst = remember { mutableStateOf(true) }
  val holder = rememberSaveableStateHolder()
  val back by rememberUpdatedState(onBack)
  val isMirrored = LocalLayoutDirection.current == LayoutDirection.Rtl

  // A window that unfolds may show the page beside its card, which has to be there again then.
  DisposableEffect(origins) { onDispose { pages.forEach { origins.open.remove(it.name) } } }

  // Adds what's new right away, so there's no frame without it.
  names.forEach { name ->
    if (pages.none { it.name == name && !it.isLeaving }) pages.add(Page(name, origins.bounds[name]?.takeIf { it.width > 0 && it.height > 0 }))
  }
  if (elsewhere != null && pages.removeAll { it.name == elsewhere }) origins.open.remove(elsewhere)
  pages.forEach { if (it.name !in names) it.isLeaving = true }

  PredictiveBackHandler(enabled = isBackEnabled && names.isNotEmpty()) { events ->
    val top = pages.lastOrNull { !it.isLeaving }
    try {
      events.collect { event ->
        top?.pull = event.progress
        top?.finger = event.touchY
        top?.isFromLeft = event.swipeEdge == 0
      }
      back()
    } catch (e: CancellationException) {
      top?.let { page -> Animatable(page.pull).animateTo(0f, Springs.medium()) { page.pull = value } }
      throw e
    }
  }

  Box(modifier.fillMaxSize()) {
    val top = pages.firstOrNull()
    Box(
      Modifier.fillMaxSize().graphicsLayer {
        // What's below moves back a little, as if it were further away.
        if (reduceMotion || top == null) return@graphicsLayer
        val k = top.shown.value * (1 - top.pull * 0.4f)
        if (top.origin == null) translationX = -size.width * 0.22f * k.coerceIn(0f, 1f) * (if (isMirrored) -1 else 1)
        else { scaleX = 1 - 0.045f * k; scaleY = scaleX }
      },
    ) { below() }

    pages.toList().forEach { item ->
      key(item) {
        LaunchedEffect(item.isLeaving) {
          if (item.isLeaving) {
            item.shown.animateTo(0f, Springs.heavy())
            origins.open.remove(item.name)
            pages.remove(item)
            holder.removeState(item.name)
          } else {
            if (item.origin != null) origins.open[item.name] = true
            // The first page after the app is made again is simply there.
            if (isFirst.value && item.origin == null && names.size == pages.size && item.shown.value == 0f && names.size > 1) item.shown.snapTo(1f)
            else item.shown.animateTo(1f, Springs.heavy())
          }
          isFirst.value = false
        }
        val color = MaterialTheme.colorScheme.surfaceContainer
        Box(
          Modifier.fillMaxSize()
            // Nothing below can be touched while a page is there.
            .pointerInput(Unit) { awaitPointerEventScope { while (true) awaitPointerEvent() } }
            .drawBehind { drawRect(Color.Black.copy(alpha = (0.32f * item.shown.value * (1 - item.pull * 0.6f)).coerceIn(0f, 1f))) },
        )
        var place by remember { mutableStateOf(Offset.Zero) }
        Box(
          Modifier.fillMaxSize().onGloballyPositioned { place = it.positionInRoot() }
            .graphicsLayer { if (reduceMotion) alpha = item.shown.value.coerceIn(0f, 1f) else item.place(this, place, isMirrored) }
            .background(color),
        ) {
          Box(Modifier.fillMaxSize().graphicsLayer {
            if (!reduceMotion && item.origin != null) alpha = part(item.shown.value, 0.12f, 0.55f)
          }) {
            holder.SaveableStateProvider(item.name) { page(item.name) }
          }
        }
      }
    }
  }
}

/** Puts the page where its spring and the finger want it. */
private fun Page.place(scope: GraphicsLayerScope, at: Offset, isMirrored: Boolean) = with(scope) {
  val k = shown.value
  val full = Rect(Offset.Zero, size)
  val held = pull * k.coerceIn(0f, 1f)
  // Held by the back gesture: smaller, towards the side it's pulled to, and following the finger up and down.
  val shrink = 1 - 0.12f * held
  val room = size.width * (1 - shrink) / 2
  val side = if (isFromLeft) 1 else -1
  val lean = ((finger - size.height / 2) / size.height).coerceIn(-0.5f, 0.5f) * size.height * 0.09f * held
  val holding = Rect(
    Offset(room + side * (room - 8.dp.toPx() * held).coerceAtLeast(0f), size.height * (1 - shrink) / 2 + lean),
    Size(size.width * shrink, size.height * shrink))
  val card = origin?.translate(-at)
  val target = if (card != null) {
    Rect(mix(card.left, holding.left, k), mix(card.top, holding.top, k), mix(card.right, holding.right, k), mix(card.bottom, holding.bottom, k))
  } else {
    val out = (1 - k) * size.width * if (isMirrored) -1 else 1
    holding.translate(out, 0f)
  }
  transformOrigin = TransformOrigin(0f, 0f)
  val scale = (target.width / full.width).coerceAtLeast(0.01f)
  scaleX = scale
  scaleY = scale
  translationX = target.left
  translationY = target.top
  val corner = if (card != null) mix(22f, 30f * minOf(1f, held * 6), k) else 30f * minOf(1f, held * 6 + (1 - k) * 4)
  clip = true
  shape = Window(target.height / scale, corner.coerceAtLeast(0f) / scale)
}

/** The top of the page, as tall as its place on the screen. */
private class Window(private val height: Float, private val corner: Float) : Shape {
  override fun createOutline(size: Size, layoutDirection: LayoutDirection, density: Density) =
    RoundedCornerShape(with(density) { (corner * density.density) }).createOutline(Size(size.width, height.coerceIn(1f, size.height)), layoutDirection, density)
}

