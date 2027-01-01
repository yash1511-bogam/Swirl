package app.bitrig.swirl.ui.settings

import androidx.annotation.StringRes
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import app.bitrig.swirl.R
import app.bitrig.swirl.store.EngineSettings
import app.bitrig.swirl.ui.AppModel
import app.bitrig.swirl.ui.parts.ChoiceRow
import app.bitrig.swirl.ui.parts.Group
import app.bitrig.swirl.ui.parts.SwitchRow
import app.bitrig.swirl.ui.parts.readable

/** Regular checks on the Advanced page (D2): whether finished downloads are read again from time to time, and how often. */
@Composable
fun CheckingGroup(app: AppModel) {
  val settings by app.settings.state.collectAsStateWithLifecycle()
  Group(Modifier.readable(), stringResource(R.string.regular_checks), stringResource(R.string.regular_checks_note)) {
    row {
      SwitchRow(stringResource(R.string.check_regularly), settings.regularChecks, icon = R.drawable.ic_verify) {
        app.settings.set(EngineSettings::regularChecks, it)
      }
    }
    if (settings.regularChecks) {
      row {
        ChoiceRow(stringResource(R.string.how_often), intervals, settings.regularCheckDays, { stringResource(intervalName(it)) }, icon = R.drawable.ic_calendar) {
          app.settings.set(EngineSettings::regularCheckDays, it)
        }
      }
    }
  }
}

/** The engine's `CheckSettings.intervals`, in days. */
private val intervals = listOf(7, 30, 90)

@StringRes
private fun intervalName(days: Int) = when {
  days <= 7 -> R.string.every_week
  days > 30 -> R.string.every_three_months
  else -> R.string.every_month
}
