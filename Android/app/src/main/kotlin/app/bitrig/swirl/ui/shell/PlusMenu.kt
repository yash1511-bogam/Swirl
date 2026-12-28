package app.bitrig.swirl.ui.shell

import androidx.activity.compose.BackHandler
import androidx.compose.animation.animateColorAsState
import androidx.compose.animation.core.Animatable
import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.gestures.awaitEachGesture
import androidx.compose.foundation.gestures.awaitFirstDown
import androidx.compose.foundation.gestures.detectTapGestures
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.interaction.collectIsPressedAsState
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.wrapContentSize
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.text.TextAutoSize
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.derivedStateOf
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.drawBehind
import androidx.compose.ui.draw.rotate
import androidx.compose.ui.geometry.CornerRadius
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Rect
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.TransformOrigin
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.input.pointer.PointerEventPass
import androidx.compose.ui.input.pointer.PointerInputScope
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.layout.boundsInRoot
import androidx.compose.ui.layout.layout
import androidx.compose.ui.layout.onGloballyPositioned
import androidx.compose.ui.layout.positionInRoot
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalLayoutDirection
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Constraints
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.LayoutDirection
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import app.bitrig.swirl.R
import app.bitrig.swirl.feel.LocalHaptics
import app.bitrig.swirl.feel.Springs
import app.bitrig.swirl.feel.mix
import app.bitrig.swirl.feel.part
import app.bitrig.swirl.feel.sinks
import app.bitrig.swirl.glass.Backdrop
import app.bitrig.swirl.glass.glass
import app.bitrig.swirl.glass.lightsUpWhenTouched
import app.bitrig.swirl.glass.rememberTouchGlow
import app.bitrig.swirl.ui.theme.LocalIsDark
import kotlin.math.roundToInt

class PlusChoice(val icon: Int, val title: String, val act: () -> Unit)

/** The round button that adds things. */
@Composable
fun PlusButton(isOpen: Boolean, backdrop: Backdrop, modifier: Modifier = Modifier, diameter: Dp = 62.dp, toggle: () -> Unit) {
  val glow = rememberTouchGlow()
  val interaction = remember { MutableInteractionSource() }
  val turn = remember { Animatable(0f) }
  LaunchedEffect(isOpen) { turn.animateTo(if (isOpen) 135f else 0f, Springs.medium()) }
  val label = stringResource(R.string.add_transfer)
  val state = stringResource(if (isOpen) R.string.expanded else R.string.collapsed)
  Box(
    modifier.size(diameter).sinks(interaction, 0.9f).lightsUpWhenTouched(glow)
      .glass(backdrop, MaterialTheme.colorScheme.primary.copy(alpha = 0.72f), glow = glow)
      .clickable(interaction, null, role = Role.Button, onClick = toggle)
      .semantics { contentDescription = label; stateDescription = state },
    Alignment.Center,
  ) { Icon(painterResource(R.drawable.ic_add), null, Modifier.size(30.dp).rotate(turn.value), MaterialTheme.colorScheme.onPrimary) }
}

/** Everything that can be added, on a piece of glass that grows out of the button. */
@Composable
fun PlusMenu(isOpen: Boolean, choices: List<PlusChoice>, backdrop: Backdrop, modifier: Modifier = Modifier, close: () -> Unit) {
  val shown = remember { Animatable(0f) }
  var isThere by remember { mutableStateOf(false) }
  LaunchedEffect(isOpen) {
    if (isOpen) isThere = true
    shown.animateTo(if (isOpen) 1f else 0f, Springs.medium())
    if (!isOpen) isThere = false
  }
  BackHandler(isOpen, close)
  if (!isThere && !isOpen) return
  Box(Modifier.fillMaxSize()) {
    Box(
      Modifier.fillMaxSize().graphicsLayer { alpha = shown.value.coerceIn(0f, 1f) }.background(Color.Black.copy(alpha = 0.28f))
        .pointerInput(Unit) { detectTapGestures { close() } })
    Box(
      modifier.graphicsLayer {
        val k = shown.value.coerceAtLeast(0f)
        transformOrigin = TransformOrigin(0.92f, 1f)
        scaleX = 0.2f + 0.8f * k
        scaleY = 0.12f + 0.88f * k
        alpha = part(k, 0.02f, 0.25f)
      }.width(312.dp).glass(backdrop, MaterialTheme.colorScheme.surfaceContainerHigh.copy(alpha = 0.72f), 30.dp, blur = 14.dp),
    ) {
      Column(Modifier.verticalScroll(rememberScrollState()).padding(12.dp), Arrangement.spacedBy(2.dp)) {
        choices.forEachIndexed { index, choice ->
          Row(
            Modifier.fillMaxWidth().clip(MaterialTheme.shapes.largeIncreased)
              .clickable(role = Role.Button) {
                close()
                choice.act()
              }
              .graphicsLayer {
                // The ones near the button arrive first.
                val late = (choices.size - 1 - index) * 0.07f
                val k = part(shown.value, 0.25f + late, 0.75f + late)
                alpha = k
                translationY = (1 - k) * 24f
              }
              .heightIn(min = 56.dp).padding(horizontal = 12.dp),
            Arrangement.spacedBy(16.dp), Alignment.CenterVertically,
          ) {
            Box(Modifier.size(40.dp).clip(CircleShape).background(MaterialTheme.colorScheme.primaryContainer), Alignment.Center) {
              Icon(painterResource(choice.icon), null, Modifier.size(22.dp), MaterialTheme.colorScheme.onPrimaryContainer)
            }
            Text(choice.title, style = MaterialTheme.typography.titleMedium)
          }
        }
      }
    }
  }
}

/** How wide the round + button is on an iPhone, and how far it floats above the bars. */
val addSize = 60.dp
val addGap = 12.dp

/**
 * The + button in Swirl's own look: iOS/App/Transfers/AddMenu.swift. It opens into its choices as one piece of glass. It works like a key
 * on a keyboard, too: press, slide to a choice and let go.
 * @param room The most height it may take up.
 * @param diameter How large the button is. In the row of a wide window it's as tall as everything else there.
 */
@Composable
fun AddMenu(isOpen: Boolean, choices: List<PlusChoice>, backdrop: Backdrop, room: Dp, modifier: Modifier = Modifier, diameter: Dp = addSize, set: (Boolean) -> Unit) {
  val haptics = LocalHaptics.current
  val isDark = LocalIsDark.current
  val shown = remember { Animatable(0f) }
  LaunchedEffect(isOpen) { shown.animateTo(if (isOpen) 1f else 0f, Springs.medium()) }
  BackHandler(isOpen) { set(false) }
  val isThere by remember { derivedStateOf { shown.value > 0.01f } }
  val glow = rememberTouchGlow()
  val interaction = remember { MutableInteractionSource() }
  // While it's closed, everything behind it can be seen through it.
  val tint by animateColorAsState(if (isOpen) glassTint() else if (isDark) Color(0xFF303033).copy(alpha = 0.42f) else Color.White.copy(alpha = 0.34f), label = "tint")
  val anchor = Alignment.BottomEnd
  val isMirrored = LocalLayoutDirection.current == LayoutDirection.Rtl
  val row = 52.dp * LocalDensity.current.fontScale.coerceIn(1f, 1.5f)
  val tall = (row * choices.size + diameter + 12.dp).coerceAtMost(room)
  val wide = 288.dp

  // The finger that opened it, and what it's over
  val places = remember { mutableMapOf<Int, Rect>() }
  var corner by remember { mutableStateOf(Offset.Zero) }
  var lit by remember { mutableStateOf<Int?>(null) }
  val isOpenNow by rememberUpdatedState(isOpen)
  val change by rememberUpdatedState(set)
  val now by rememberUpdatedState(choices)
  fun choose(index: Int) {
    change(false)
    now[index].act()
  }
  val label = stringResource(R.string.add_transfer)
  val state = stringResource(if (isOpen) R.string.expanded else R.string.collapsed)

  Box(
    modifier.layout { measurable, _ ->
      val k = shown.value.coerceAtLeast(0f)
      val width = mix(diameter.toPx(), wide.toPx(), k).roundToInt()
      val height = mix(diameter.toPx(), tall.toPx(), k).roundToInt()
      val placeable = measurable.measure(Constraints.fixed(width, height))
      layout(width, height) { placeable.place(0, 0) }
    }.sinks(interaction, 0.92f).lightsUpWhenTouched(glow).appleGlass(backdrop, glow, diameter / 2, tint, if (isOpen) 14.dp else 4.dp),
  ) {
    if (isOpen || isThere) Column(
      Modifier.align(anchor).padding(bottom = diameter).wrapContentSize(anchor, unbounded = true).width(wide).height(tall - diameter).graphicsLayer {
        val k = shown.value.coerceIn(0f, 1f)
        alpha = part(k, 0.25f, 0.85f)
        transformOrigin = TransformOrigin(if (isMirrored) 0f else 1f, 1f)
        scaleX = mix(0.6f, 1f, k)
        scaleY = scaleX
      }.verticalScroll(rememberScrollState()).padding(top = 12.dp),
    ) {
      choices.forEachIndexed { index, choice ->
        val press = remember { MutableInteractionSource() }
        val isPressed by press.collectIsPressedAsState()
        val shade by animateFloatAsState(if (lit == index || isPressed) 0.1f else 0f, Springs.light(), label = "lit")
        val ink = MaterialTheme.colorScheme.onSurface
        Row(
          Modifier.fillMaxWidth().height(row).onGloballyPositioned { places[index] = it.boundsInRoot() }.clickable(press, null, isOpen, role = Role.Button) { choose(index) }
            .drawBehind {
              val side = 8.dp.toPx()
              val edge = 2.dp.toPx()
              drawRoundRect(ink.copy(alpha = shade.coerceIn(0f, 1f)), Offset(side, edge), Size(size.width - side * 2, size.height - edge * 2), CornerRadius(20.dp.toPx()))
            }.padding(horizontal = 20.dp),
          Arrangement.spacedBy(12.dp), Alignment.CenterVertically,
        ) {
          Box(Modifier.width(30.dp), Alignment.Center) { Icon(painterResource(choice.icon), null, Modifier.size(24.dp), MaterialTheme.colorScheme.primary) }
          val style = MaterialTheme.typography.bodyLarge.copy(fontWeight = FontWeight.Medium)
          Text(choice.title, Modifier.weight(1f), style = style, maxLines = 1, overflow = TextOverflow.Ellipsis, autoSize = TextAutoSize.StepBased(11.sp, style.fontSize, 0.5.sp))
        }
      }
    }
    Box(
      Modifier.align(anchor).size(diameter).onGloballyPositioned { corner = it.positionInRoot() }
        .pointerInput(Unit) {
          slides(
            begin = {
              if (!isOpenNow) {
                haptics.lift()
                change(true)
              }
            },
            move = { finger ->
              val at = finger + corner
              // A little beside a choice still counts.
              val over = places.entries.firstOrNull { (_, place) -> at.y >= place.top && at.y < place.bottom && at.x > place.left - 40.dp.toPx() && at.x < place.right + 40.dp.toPx() }?.key
              if (over != lit && over != null) haptics.select()
              lit = over
            },
            end = { wasOpen ->
              val index = lit
              lit = null
              if (index != null) {
                haptics.land()
                choose(index)
              } else if (wasOpen) change(false)
            }) { isOpenNow }
        }
        .clickable(interaction, null, role = Role.Button) { change(!isOpenNow) }.semantics { contentDescription = label; stateDescription = state },
      Alignment.Center,
    ) {
      Icon(painterResource(R.drawable.ic_add), null, Modifier.size(if (diameter < addSize) 30.dp else 34.dp).graphicsLayer { rotationZ = 135f * shown.value }, MaterialTheme.colorScheme.onSurface)
    }
  }
}

/** Follows a finger that's held on the button or slides off it. One that only touches it is left to the button. */
private suspend fun PointerInputScope.slides(begin: () -> Unit, move: (Offset) -> Unit, end: (wasOpen: Boolean) -> Unit, isOpen: () -> Boolean) = awaitEachGesture {
  val down = awaitFirstDown(requireUnconsumed = false, pass = PointerEventPass.Initial)
  val wasOpen = isOpen()
  var isSliding = false
  var isOver = false
  withTimeoutOrNull(220) {
    while (!isSliding && !isOver) {
      val change = awaitPointerEvent(PointerEventPass.Initial).changes.firstOrNull { it.id == down.id }
      if (change == null || !change.pressed) isOver = true
      else if ((change.position - down.position).getDistance() > 14.dp.toPx()) isSliding = true
    }
  }
  if (isOver) return@awaitEachGesture
  begin()
  while (true) {
    val change = awaitPointerEvent(PointerEventPass.Initial).changes.firstOrNull { it.id == down.id } ?: break
    // It isn't a touch of the button any more.
    change.consume()
    if (!change.pressed) break
    move(change.position)
  }
  end(wasOpen)
}
