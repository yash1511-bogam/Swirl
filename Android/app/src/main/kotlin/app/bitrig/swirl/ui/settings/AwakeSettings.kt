package app.bitrig.swirl.ui.settings

import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.pluralStringResource
import androidx.compose.ui.res.stringResource
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import app.bitrig.swirl.R
import app.bitrig.swirl.service.Awake
import app.bitrig.swirl.store.EngineSettings
import app.bitrig.swirl.ui.AppModel
import app.bitrig.swirl.ui.parts.ChoiceRow
import app.bitrig.swirl.ui.parts.Group
import app.bitrig.swirl.ui.parts.readable

/** Whether the processor and Wi-Fi are kept awake while the screen is off, and on battery how far down. On the battery page. */
@Composable
fun AwakeSettings(app: AppModel) {
  val settings by app.settings.state.collectAsStateWithLifecycle()
  val store = app.settings
  Group(Modifier.readable(), footer = stringResource(R.string.keep_awake_note)) {
    row {
      ChoiceRow(stringResource(R.string.keep_awake), Awake.choices, settings.keepAwake, { stringResource(Awake.name(it)) }, icon = R.drawable.ic_bolt) {
        store.set(EngineSettings::keepAwake, it)
      }
    }
    row {
      ChoiceRow(
        stringResource(R.string.on_battery), Awake.batteryLevels, Awake.batteryLevel(settings.keepAwakeBatteryLevel), { batteryName(it) },
        icon = R.drawable.ic_battery, isEnabled = settings.keepAwake != Awake.NEVER,
      ) { store.set(EngineSettings::keepAwakeBatteryLevel, it) }
    }
  }
}

@Composable
private fun batteryName(level: Int) = when {
  level <= 0 -> stringResource(R.string.battery_any)
  level >= 100 -> stringResource(R.string.never)
  else -> pluralStringResource(R.plurals.battery_above, level, level)
}
