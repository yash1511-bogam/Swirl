package app.bitrig.swirl.ui.settings

import android.content.Intent
import android.os.PowerManager
import android.provider.Settings
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.selection.selectable
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.LifecycleResumeEffect
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import app.bitrig.swirl.R
import app.bitrig.swirl.feel.Haptic
import app.bitrig.swirl.feel.HapticKind
import app.bitrig.swirl.feel.HapticStrength
import app.bitrig.swirl.feel.Haptics
import app.bitrig.swirl.feel.LocalHaptics
import app.bitrig.swirl.feel.sinks
import app.bitrig.swirl.system.Folders
import app.bitrig.swirl.ui.AppModel
import app.bitrig.swirl.ui.parts.Card
import app.bitrig.swirl.ui.parts.Group
import app.bitrig.swirl.ui.parts.LinkRow
import app.bitrig.swirl.ui.parts.ListPage
import app.bitrig.swirl.ui.parts.Row
import app.bitrig.swirl.ui.parts.SectionTitle
import app.bitrig.swirl.ui.parts.SwitchRow
import app.bitrig.swirl.ui.parts.Toggle
import app.bitrig.swirl.ui.parts.accentFill
import app.bitrig.swirl.ui.parts.readable
import app.bitrig.swirl.ui.theme.LocalStatusColors
import app.bitrig.swirl.ui.theme.LocalTones
import app.bitrig.swirl.ui.theme.isMaterial
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch

private class KindText(val title: Int, val detail: Int, val icon: Int, val samples: List<Haptic>)

private val kinds = mapOf(
  HapticKind.Controls to KindText(R.string.haptic_controls, R.string.haptic_controls_detail, R.drawable.ic_sign_advanced, listOf(Haptic.Select, Haptic.Step, Haptic.SwitchOn)),
  HapticKind.Gestures to KindText(R.string.haptic_gestures, R.string.haptic_gestures_detail, R.drawable.ic_swipe, listOf(Haptic.Lift, Haptic.Arm, Haptic.Land)),
  HapticKind.Results to KindText(R.string.haptic_results, R.string.haptic_results_detail, R.drawable.ic_check_circle, listOf(Haptic.Success)))

private val single = listOf(
  Haptic.Select to R.string.haptic_select, Haptic.Step to R.string.haptic_step, Haptic.SwitchOn to R.string.haptic_switch, Haptic.Arm to R.string.haptic_arm,
  Haptic.Lift to R.string.haptic_lift, Haptic.Swap to R.string.haptic_swap, Haptic.Land to R.string.haptic_land, Haptic.Success to R.string.haptic_success,
  Haptic.Warning to R.string.haptic_warning, Haptic.Failure to R.string.haptic_failure)

/** What can be felt, how strongly, and a way to try all of it. */
@Composable
fun HapticsPage(app: AppModel, back: (() -> Unit)?) {
  val prefs by app.swirl.prefs.state.collectAsStateWithLifecycle()
  val haptics = LocalHaptics.current
  val scope = rememberCoroutineScope()
  val chosen = prefs.haptics
  val context = LocalContext.current
  // Android doesn't vibrate for apps while it saves the battery.
  var savesPower by remember { mutableStateOf(false) }
  LifecycleResumeEffect(Unit) {
    savesPower = context.getSystemService(PowerManager::class.java).isPowerSaveMode
    onPauseOrDispose {}
  }
  fun trySome(samples: List<Haptic>) = scope.launch {
    samples.forEach {
      haptics.tryOut(it)
      delay(320)
    }
  }
  ListPage(stringResource(Pane.haptics.title), back) {
    item {
      Group(modifier = Modifier.readable(), footer = stringResource(R.string.haptics_phone)) {
        row { SwitchRow(stringResource(R.string.haptics), chosen.isOn, stringResource(R.string.haptics_detail), R.drawable.ic_sign_haptics) { app.swirl.prefs.update { copy(haptics = this.haptics.copy(isOn = it)) } } }
      }
    }
    if (!chosen.isOn) return@ListPage
    if (savesPower) item {
      Group(Modifier.readable()) {
        row {
          LinkRow(stringResource(R.string.haptics_saver), icon = R.drawable.ic_warning, isOutside = true, iconColor = LocalStatusColors.current.warning) {
            Folders.start(context, Intent(Settings.ACTION_BATTERY_SAVER_SETTINGS))
          }
        }
      }
    }
    item {
      Column(Modifier.readable()) {
        SectionTitle(stringResource(R.string.haptic_strength))
        fun set(strength: HapticStrength) {
          app.swirl.prefs.update { copy(haptics = this.haptics.copy(strength = strength)) }
          haptics.tryOut(Haptic.Arm, strength)
        }
        if (isMaterial) Segments(HapticStrength.entries, chosen.strength, { stringResource(strengthName(it)) }, isFelt = false, choose = ::set)
        else Card { Row(Modifier.padding(12.dp), Arrangement.spacedBy(8.dp)) { HapticStrength.entries.forEach { StrengthTile(it, it == chosen.strength, Modifier.weight(1f)) { set(it) } } } }
      }
    }
    item {
      Group(Modifier.readable(), stringResource(R.string.haptic_kinds)) {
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
      Group(Modifier.readable(), stringResource(R.string.haptic_try)) { single.forEach { (haptic, title) -> row { TryRow(stringResource(title), haptic, haptics) } } }
    }
  }
}

private fun strengthName(strength: HapticStrength) = when (strength) {
  HapticStrength.Subtle -> R.string.haptic_subtle
  HapticStrength.Standard -> R.string.haptic_standard
  HapticStrength.Strong -> R.string.haptic_strong
}

/** How strong it is, as a small wave. */
@Composable
private fun StrengthTile(strength: HapticStrength, isChosen: Boolean, modifier: Modifier, choose: () -> Unit) {
  val interaction = remember { MutableInteractionSource() }
  val wave = if (isChosen) Color.White else MaterialTheme.colorScheme.primary
  val shape = RoundedCornerShape(18.dp)
  Column(
    modifier.sinks(interaction).clip(shape).background(if (isChosen) accentFill else SolidColor(LocalTones.current.well)).selectable(isChosen, interaction, null, role = Role.RadioButton, onClick = choose)
      .padding(vertical = 14.dp),
    Arrangement.spacedBy(10.dp), Alignment.CenterHorizontally,
  ) {
    Row(Modifier.height(24.dp), Arrangement.spacedBy(3.5.dp), Alignment.CenterVertically) {
      listOf(0.35f, 0.7f, 1f, 0.7f, 0.35f).forEach { part ->
        Box(Modifier.size(3.5.dp, (3.5f + part * when (strength) { HapticStrength.Subtle -> 3f; HapticStrength.Standard -> 11f; HapticStrength.Strong -> 20f }).dp).background(wave, CircleShape))
      }
    }
    Text(stringResource(strengthName(strength)), color = if (isChosen) Color.White else MaterialTheme.colorScheme.onSurface, style = MaterialTheme.typography.labelLarge, maxLines = 1, overflow = TextOverflow.Ellipsis)
  }
}

/** Touching the words tries it; the switch at the end is for itself. */
@Composable
private fun KindRow(text: KindText, isOn: Boolean, tryIt: () -> Unit, change: (Boolean) -> Unit) {
  val title = stringResource(text.title)
  Row(title, Modifier.clickable(onClickLabel = stringResource(R.string.haptic_try), role = Role.Button, onClick = tryIt), stringResource(text.detail), text.icon) {
    Toggle(isOn, change, Modifier.semantics { contentDescription = title })
  }
}

@Composable
private fun TryRow(title: String, haptic: Haptic, haptics: Haptics) {
  Row(title, Modifier.clickable(role = Role.Button) { haptics.tryOut(haptic) }) {
    Icon(painterResource(R.drawable.ic_sign_touch), null, Modifier.padding(end = 4.dp).size(20.dp), MaterialTheme.colorScheme.outline)
  }
}
