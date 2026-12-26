package app.bitrig.swirl.ui.settings

import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Switch
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import app.bitrig.swirl.R
import app.bitrig.swirl.feel.Haptic
import app.bitrig.swirl.feel.HapticKind
import app.bitrig.swirl.feel.HapticStrength
import app.bitrig.swirl.feel.Haptics
import app.bitrig.swirl.feel.LocalHaptics
import app.bitrig.swirl.ui.AppModel
import app.bitrig.swirl.ui.parts.Group
import app.bitrig.swirl.ui.parts.ListPage
import app.bitrig.swirl.ui.parts.Row
import app.bitrig.swirl.ui.parts.SectionTitle
import app.bitrig.swirl.ui.parts.SwitchRow
import app.bitrig.swirl.ui.parts.readable
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch

private class KindText(val title: Int, val detail: Int, val icon: Int, val samples: List<Haptic>)

private val kinds = mapOf(
  HapticKind.Controls to KindText(R.string.haptic_controls, R.string.haptic_controls_detail, R.drawable.ic_tune, listOf(Haptic.Select, Haptic.Step, Haptic.SwitchOn)),
  HapticKind.Gestures to KindText(R.string.haptic_gestures, R.string.haptic_gestures_detail, R.drawable.ic_swipe, listOf(Haptic.Lift, Haptic.Arm, Haptic.Land)),
  HapticKind.Results to KindText(R.string.haptic_results, R.string.haptic_results_detail, R.drawable.ic_check_circle, listOf(Haptic.Success)))

private val single = listOf(
  Haptic.Select to R.string.haptic_select, Haptic.Step to R.string.haptic_step, Haptic.SwitchOn to R.string.haptic_switch, Haptic.Arm to R.string.haptic_arm,
  Haptic.Lift to R.string.haptic_lift, Haptic.Swap to R.string.haptic_swap, Haptic.Land to R.string.haptic_land, Haptic.Success to R.string.haptic_success,
  Haptic.Warning to R.string.haptic_warning, Haptic.Failure to R.string.haptic_failure)

/** What can be felt, how strongly, and a way to try all of it. */
@Composable
fun HapticsPage(app: AppModel, back: () -> Unit) {
  val prefs by app.swirl.prefs.state.collectAsStateWithLifecycle()
  val haptics = LocalHaptics.current
  val scope = rememberCoroutineScope()
  val chosen = prefs.haptics
  fun trySome(samples: List<Haptic>) = scope.launch {
    samples.forEach {
      haptics.tryOut(it)
      delay(320)
    }
  }
  ListPage(stringResource(Pane.haptics.title), back) {
    item {
      Group(modifier = Modifier.readable(), footer = stringResource(R.string.haptics_phone)) {
        row { SwitchRow(stringResource(R.string.haptics), chosen.isOn, stringResource(R.string.haptics_detail), R.drawable.ic_vibration) { app.swirl.prefs.update { copy(haptics = this.haptics.copy(isOn = it)) } } }
      }
    }
    if (!chosen.isOn) return@ListPage
    item {
      Column(Modifier.readable()) {
        SectionTitle(stringResource(R.string.haptic_strength))
        Segments(HapticStrength.entries, chosen.strength, { stringResource(strengthName(it)) }, isFelt = false) {
          app.swirl.prefs.update { copy(haptics = this.haptics.copy(strength = it)) }
          haptics.tryOut(Haptic.Arm, it)
        }
      }
    }
    item {
      Group(stringResource(R.string.haptic_kinds), Modifier.readable()) {
        kinds.forEach { (kind, text) ->
          row {
            KindRow(text, chosen.has(kind), { trySome(text.samples) }) { on ->
              app.swirl.prefs.update { copy(haptics = this.haptics.with(kind, on)) }
              if (on) trySome(text.samples) else haptics.switched(false)
            }
          }
        }
      }
    }
    item {
      Group(stringResource(R.string.haptic_try), Modifier.readable()) { single.forEach { (haptic, title) -> row { TryRow(stringResource(title), haptic, haptics) } } }
    }
  }
}

private fun strengthName(strength: HapticStrength) = when (strength) {
  HapticStrength.Subtle -> R.string.haptic_subtle
  HapticStrength.Standard -> R.string.haptic_standard
  HapticStrength.Strong -> R.string.haptic_strong
}

/** Touching the words tries it; the switch at the end is for itself. */
@Composable
private fun KindRow(text: KindText, isOn: Boolean, tryIt: () -> Unit, change: (Boolean) -> Unit) {
  val title = stringResource(text.title)
  Row(title, Modifier.clickable(onClickLabel = stringResource(R.string.haptic_try), role = Role.Button, onClick = tryIt), stringResource(text.detail), text.icon) {
    Switch(isOn, change, Modifier.semantics { contentDescription = title })
  }
}

@Composable
private fun TryRow(title: String, haptic: Haptic, haptics: Haptics) {
  Row(title, Modifier.clickable(role = Role.Button) { haptics.tryOut(haptic) }) {
    Icon(painterResource(R.drawable.ic_touch), null, Modifier.padding(end = 4.dp).size(20.dp), MaterialTheme.colorScheme.outline)
  }
}
