package app.bitrig.swirl.ui.shell

import androidx.activity.compose.BackHandler
import androidx.compose.animation.core.Animatable
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.gestures.detectTapGestures
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.rotate
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.TransformOrigin
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.ui.unit.dp
import app.bitrig.swirl.R
import app.bitrig.swirl.feel.LocalHaptics
import app.bitrig.swirl.feel.Springs
import app.bitrig.swirl.feel.part
import app.bitrig.swirl.feel.sinks
import app.bitrig.swirl.glass.Backdrop
import app.bitrig.swirl.glass.glass
import app.bitrig.swirl.glass.lightsUpWhenTouched
import app.bitrig.swirl.glass.rememberTouchGlow

class PlusChoice(val icon: Int, val title: String, val act: () -> Unit)

/** The round button that adds things. */
@Composable
fun PlusButton(isOpen: Boolean, backdrop: Backdrop, modifier: Modifier = Modifier, toggle: () -> Unit) {
  val haptics = LocalHaptics.current
  val glow = rememberTouchGlow()
  val interaction = remember { MutableInteractionSource() }
  val turn = remember { Animatable(0f) }
  LaunchedEffect(isOpen) { turn.animateTo(if (isOpen) 135f else 0f, Springs.medium()) }
  val label = stringResource(R.string.add_transfer)
  val state = stringResource(if (isOpen) R.string.expanded else R.string.collapsed)
  Box(
    modifier.size(62.dp).sinks(interaction, 0.9f).lightsUpWhenTouched(glow)
      .glass(backdrop, MaterialTheme.colorScheme.primary.copy(alpha = 0.84f), glow = glow)
      .clickable(interaction, null, role = Role.Button) {
        haptics.click()
        toggle()
      }
      .semantics { contentDescription = label; stateDescription = state },
    Alignment.Center,
  ) { Icon(painterResource(R.drawable.ic_add), null, Modifier.size(30.dp).rotate(turn.value), MaterialTheme.colorScheme.onPrimary) }
}

/** Everything that can be added, on a piece of glass that grows out of the button. */
@Composable
fun PlusMenu(isOpen: Boolean, choices: List<PlusChoice>, backdrop: Backdrop, modifier: Modifier = Modifier, close: () -> Unit) {
  val haptics = LocalHaptics.current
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
      }.width(312.dp).glass(backdrop, MaterialTheme.colorScheme.surfaceContainerHigh.copy(alpha = 0.80f), 30.dp, blur = 14.dp),
    ) {
      Column(Modifier.verticalScroll(rememberScrollState()).padding(10.dp), Arrangement.spacedBy(2.dp)) {
        choices.forEachIndexed { index, choice ->
          Row(
            Modifier.fillMaxWidth().clip(MaterialTheme.shapes.largeIncreased)
              .clickable(role = Role.Button) {
                haptics.click()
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
