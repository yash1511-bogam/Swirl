package app.bitrig.swirl.ui.settings

import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import app.bitrig.swirl.R
import app.bitrig.swirl.engine.UploadSpeed
import app.bitrig.swirl.store.EngineSettings
import app.bitrig.swirl.system.Format
import app.bitrig.swirl.ui.AppModel
import app.bitrig.swirl.ui.parts.Group
import app.bitrig.swirl.ui.parts.SwitchRow
import app.bitrig.swirl.ui.parts.readable

/** Super seeding on the Queue page: whether it starts by itself while Swirl is the only seed. Each transfer's menu has its own switch. */
@Composable
fun SuperSeedingGroup(app: AppModel) {
  val settings by app.settings.state.collectAsStateWithLifecycle()
  Group(Modifier.readable(), stringResource(R.string.super_seeding), stringResource(R.string.super_seeding_note)) {
    row {
      SwitchRow(stringResource(R.string.super_seed_alone), settings.superSeedsAutomatically, icon = R.drawable.ic_arrow_circle_up) {
        app.settings.set(EngineSettings::superSeedsAutomatically, it)
      }
    }
  }
}

/** The upload speed that Swirl finds by itself, on the Bandwidth page, and what it does now. */
@Composable
fun UploadSpeedGroup(app: AppModel) {
  val settings by app.settings.state.collectAsStateWithLifecycle()
  val state by app.transfers.state.collectAsStateWithLifecycle()
  val status = state.statistics.uploadSpeed?.takeIf { settings.findsUploadSpeed }
  val detail = status?.let { summary(it) }
  Group(Modifier.readable(), stringResource(R.string.upload_speed_section), stringResource(R.string.find_upload_speed_note)) {
    row {
      SwitchRow(stringResource(R.string.find_upload_speed), settings.findsUploadSpeed, detail = detail, icon = R.drawable.ic_speed) {
        app.settings.set(EngineSettings::findsUploadSpeed, it)
      }
    }
  }
}

/** What the automatic upload speed does now, in a few words. */
@Composable
private fun summary(status: UploadSpeed): String {
  val limit = status.limit
  return when {
    status.isTesting -> stringResource(R.string.upload_speed_testing)
    limit == null -> stringResource(R.string.upload_speed_free)
    else -> stringResource(R.string.upload_speed_up_to, Format.rate(limit.toDouble()))
  }
}
