package app.bitrig.swirl.ui.shell

import androidx.compose.animation.animateColorAsState
import androidx.compose.animation.core.Animatable
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.gestures.awaitEachGesture
import androidx.compose.foundation.gestures.awaitFirstDown
import androidx.compose.foundation.gestures.horizontalDrag
import androidx.compose.foundation.gestures.awaitHorizontalTouchSlopOrCancellation
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.defaultMinSize
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.selection.selectable
import androidx.compose.foundation.selection.selectableGroup
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.BasicText
import androidx.compose.foundation.text.TextAutoSize
import androidx.compose.material3.Badge
import androidx.compose.material3.BadgedBox
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.drawBehind
import androidx.compose.ui.draw.drawWithContent
import androidx.compose.ui.geometry.CornerRadius
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.graphics.layer.drawLayer
import androidx.compose.ui.graphics.rememberGraphicsLayer
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.input.pointer.positionChange
import androidx.compose.ui.input.pointer.util.VelocityTracker
import androidx.compose.ui.input.pointer.util.addPointerInputChange
import androidx.compose.ui.layout.onSizeChanged
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalLayoutDirection
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Density
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.LayoutDirection
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import app.bitrig.swirl.R
import app.bitrig.swirl.feel.LocalHaptics
import app.bitrig.swirl.feel.Springs
import app.bitrig.swirl.feel.mix
import app.bitrig.swirl.glass.Backdrop
import app.bitrig.swirl.glass.LensBounds
import app.bitrig.swirl.glass.TouchGlow
import app.bitrig.swirl.glass.glass
import app.bitrig.swirl.glass.lightsUpWhenTouched
import app.bitrig.swirl.glass.magnifies
import app.bitrig.swirl.glass.rememberTouchGlow
import app.bitrig.swirl.store.Tab
import app.bitrig.swirl.ui.parts.icon
import app.bitrig.swirl.ui.parts.shortTitle
import app.bitrig.swirl.ui.parts.title
import app.bitrig.swirl.ui.theme.LocalIsDark
import app.bitrig.swirl.ui.theme.isMaterial
import kotlinx.coroutines.launch
import kotlin.math.roundToInt

/** How strongly glass is coloured, so what's on it stays readable. */
@Composable
fun glassTint(): Color = when {
  !isMaterial -> if (LocalIsDark.current) Color(0xFF303033).copy(alpha = 0.66f) else Color(0xFFF6F8FB).copy(alpha = 0.7f)
  LocalIsDark.current -> MaterialTheme.colorScheme.surfaceContainerHigh.copy(alpha = 0.52f)
  else -> MaterialTheme.colorScheme.surfaceBright.copy(alpha = 0.46f)
}

/** The iPhone's glass, which has a fine edge of its own so that it also shows on plain ground. */
@Composable
fun Modifier.appleGlass(backdrop: Backdrop, glow: TouchGlow? = null, radius: Dp = Dp.Infinity, tint: Color = glassTint(), blur: Dp = 7.dp): Modifier {
  val shape = RoundedCornerShape(if (radius == Dp.Infinity) 999.dp else radius)
  return glass(backdrop, tint, radius, glow, blur).border(0.75.dp, if (LocalIsDark.current) Color.White.copy(alpha = 0.13f) else Color.Black.copy(alpha = 0.13f), shape)
}

/** What lies under the chosen section of a bar: a shade darker than the glass. */
@Composable
internal fun lensColor(): Color = if (LocalIsDark.current) Color(0xFF141416) else Color(0xFFE0E2E6)

/**
 * The sections, on a floating piece of glass. A lens lies over the chosen one. It can be picked up and slid
 * to another: it comes off the bar, magnifies what's under it, clicks over each section and settles on the
 * nearest one when it's let go.
 * @param isLow Puts the names beside the icons, for a phone on its side.
 * @param hasNames Whether there's room for the names. They're read out either way.
 * @param tall How tall it is. In the row of a wide window it's as tall as everything else there.
 */
@Composable
fun TabBar(chosen: Tab, badges: Map<Tab, Int>, backdrop: Backdrop, modifier: Modifier = Modifier, isLow: Boolean = false, hasNames: Boolean = true, tall: Dp = if (isLow) 48.dp else 62.dp, choose: (Tab) -> Unit) {
  val isMaterial = isMaterial
  val haptics = LocalHaptics.current
  val scope = rememberCoroutineScope()
  val glow = rememberTouchGlow()
  val tabs = Tab.entries
  val at = remember { Animatable(chosen.ordinal.toFloat()) }
  val lift = remember { Animatable(0f) }
  var held by remember { mutableStateOf(false) }
  var over by remember { mutableIntStateOf(chosen.ordinal) }
  var width by remember { mutableIntStateOf(1) }
  val pick by rememberUpdatedState(choose)
  val now by rememberUpdatedState(chosen)
  val content = rememberGraphicsLayer()
  val lens = if (isMaterial) MaterialTheme.colorScheme.secondaryContainer else lensColor()

  LaunchedEffect(chosen) {
    over = chosen.ordinal
    if (!held) at.animateTo(chosen.ordinal.toFloat(), Springs.medium())
  }

  val isMirrored = LocalLayoutDirection.current == LayoutDirection.Rtl
  val bounds: Density.() -> LensBounds = {
    val step = width / tabs.size.toFloat()
    val grow = mix(1f, 1.16f, lift.value)
    // The iPhone's leaves the same room all around it.
    val size = if (isMaterial) Size((step - 6.dp.toPx()) * grow, (tall - 10.dp).toPx() * grow) else Size(step * grow, (tall - 8.dp).toPx() * grow)
    LensBounds(Offset((if (isMirrored) tabs.size - 1 - at.value else at.value) * step + step / 2 - size.width / 2, tall.toPx() / 2 - size.height / 2), size, lift.value)
  }

  Box(modifier.height(tall).testTag("tabs").lightsUpWhenTouched(glow)) {
    // Beside the lens rather than around it, so the lens can rise past its edge.
    Box(if (isMaterial) Modifier.matchParentSize().glass(backdrop, glassTint(), glow = glow) else Modifier.matchParentSize().appleGlass(backdrop, glow))
    Box(
      Modifier.fillMaxSize().padding(horizontal = 4.dp)
        .onSizeChanged { width = it.width }
        .pointerInput(width, isMirrored) {
          val step = width / tabs.size.toFloat()
          fun across(x: Float) = if (isMirrored) width - x else x
          awaitEachGesture {
            val down = awaitFirstDown(requireUnconsumed = false)
            val slop = awaitHorizontalTouchSlopOrCancellation(down.id) { change, _ -> change.consume() } ?: return@awaitEachGesture
            val velocity = VelocityTracker()
            held = true
            haptics.lift()
            scope.launch { lift.animateTo(1f, Springs.light()) }
            scope.launch { at.animateTo((across(slop.position.x) / step - 0.5f).coerceIn(-0.2f, tabs.size - 0.8f), Springs.light()) }
            val done = horizontalDrag(slop.id) { change ->
              velocity.addPointerInputChange(change)
              if (change.positionChange() != Offset.Zero) change.consume()
              val place = (across(change.position.x) / step - 0.5f).coerceIn(-0.25f, tabs.size - 0.75f)
              scope.launch { at.snapTo(place) }
              val nearest = place.roundToInt().coerceIn(tabs.indices)
              if (nearest != over) {
                over = nearest
                haptics.select()
              }
            }
            held = false
            haptics.land(0.6f)
            scope.launch { lift.animateTo(0f, Springs.medium()) }
            val target = if (done) over else now.ordinal
            scope.launch { at.animateTo(target.toFloat(), Springs.medium(), velocity.calculateVelocity().x / step * (if (isMirrored) -1 else 1)) }
            if (done) pick(tabs[target]) else over = target
          }
        }
        .drawBehind {
          val lies = bounds()
          drawRoundRect(lens.copy(alpha = mix(0.85f, 0.35f, lies.lift)), lies.topLeft, lies.size, CornerRadius(lies.size.height / 2))
        },
    ) {
      Row(
        Modifier.fillMaxSize().selectableGroup().drawWithContent {
          content.record { this@drawWithContent.drawContent() }
          drawLayer(content)
        },
      ) {
        // What's in the bar doesn't follow very large text sizes: five of them have to fit.
        val density = LocalDensity.current
        CompositionLocalProvider(LocalDensity provides Density(density.density, density.fontScale.coerceAtMost(1.15f))) { tabs.forEach { tab -> TabItem(tab, (if (held) tabs[over] else chosen) == tab, badges[tab] ?: 0, isLow, hasNames, if (isMaterial) 24.dp else if (hasNames && tall < 62.dp && !isLow) 26.dp else 30.dp, Modifier.weight(1f)) { pick(tab) } } }
      }
      Box(Modifier.fillMaxSize().magnifies(content, bounds, lens))
    }
  }
}

@Composable
private fun TabItem(tab: Tab, isChosen: Boolean, badge: Int, isLow: Boolean, hasNames: Boolean, iconSize: Dp, modifier: Modifier, choose: () -> Unit) {
  val haptics = LocalHaptics.current
  val colors = MaterialTheme.colorScheme
  val isMaterial = isMaterial
  val color by animateColorAsState(
    if (isMaterial) (if (isChosen) colors.onSecondaryContainer else colors.onSurfaceVariant) else if (isChosen) colors.primary else colors.onSurface, Springs.light(), label = "tab")
  val name = stringResource(tab.title)
  val touch = modifier.fillMaxHeight().selectable(isChosen, null, null, role = Role.Tab) {
    if (!isChosen) haptics.select()
    choose()
  }.semantics { contentDescription = name }
  val sign = @Composable {
    BadgedBox({ if (badge > 0) TabBadge(badge) }) {
      Icon(painterResource(tab.icon), null, Modifier.size(iconSize).graphicsLayer {
        scaleX = if (isChosen && isMaterial) 1.08f else 1f
        scaleY = scaleX
      }, color)
    }
  }
  val word = @Composable { words: Modifier ->
    BasicText(
      stringResource(tab.shortTitle), words,
      MaterialTheme.typography.labelSmall.copy(color = color, fontWeight = if (!isMaterial) FontWeight.SemiBold else if (isChosen) FontWeight.Bold else FontWeight.Medium),
      overflow = TextOverflow.Ellipsis, maxLines = 1, autoSize = TextAutoSize.StepBased(8.sp, if (isLow) 13.sp else 11.sp, 0.5.sp))
  }
  if (!hasNames) Box(touch, Alignment.Center) { sign() }
  else if (isLow) Row(touch.padding(horizontal = 8.dp), Arrangement.spacedBy(8.dp, Alignment.CenterHorizontally), Alignment.CenterVertically) {
    sign()
    word(Modifier.weight(1f, fill = false))
  } else Column(touch, Arrangement.spacedBy(1.dp, Alignment.CenterVertically), Alignment.CenterHorizontally) {
    sign()
    word(Modifier.padding(horizontal = 4.dp))
  }
}

/** How much is new, in a red circle. */
@Composable
internal fun TabBadge(count: Int) {
  val style = MaterialTheme.typography.labelSmall.copy(color = MaterialTheme.colorScheme.onError)
  val text = if (count > 99) "99+" else count.toString()
  if (isMaterial) return Badge { BasicText(text, style = style) }
  Box(Modifier.defaultMinSize(18.dp, 18.dp).background(MaterialTheme.colorScheme.error, CircleShape).padding(horizontal = 5.dp), Alignment.Center) { BasicText(text, style = style.copy(fontSize = 12.sp, lineHeight = 16.sp)) }
}
