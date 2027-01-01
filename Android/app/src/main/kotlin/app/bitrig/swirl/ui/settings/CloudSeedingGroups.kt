package app.bitrig.swirl.ui.settings

import androidx.compose.foundation.lazy.LazyListScope
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.produceState
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import app.bitrig.swirl.R
import app.bitrig.swirl.engine.CloudSeedingEstimate
import app.bitrig.swirl.engine.CloudSeedingSettings
import app.bitrig.swirl.system.Format
import app.bitrig.swirl.ui.AppModel
import app.bitrig.swirl.ui.parts.ChoiceRow
import app.bitrig.swirl.ui.parts.Group
import app.bitrig.swirl.ui.parts.SwitchRow
import app.bitrig.swirl.ui.parts.readable

/**
 * Seeding from the cloud, on the Downloads page: whether transfers go on sharing their files from the cloud once they
 * arrived, how much may be read from each connection in a month, and what that would read now, said before it's turned on.
 */
fun LazyListScope.cloudSeedingItems(app: AppModel) {
  // They're the server's while one is shown.
  item { ServerSettings(app) { CloudSeedingGroup(app) } }
}

@Composable
private fun CloudSeedingGroup(app: AppModel) {
  val settings by app.settings.state.collectAsStateWithLifecycle()
  val seeding = settings.cloudSeeding
  val estimate by produceState<CloudSeedingEstimate?>(null, seeding) { value = runCatching { app.settings.cloudSeedingEstimate() }.getOrNull() }
  val summary = estimate?.takeIf { it.transfers > 0 }?.let { found ->
    listOfNotNull(
      stringResource(R.string.cloud_seeding_estimate, found.transfers, Format.bytes(found.reading)),
      found.monthAtUploadLimit?.let { stringResource(R.string.cloud_seeding_upload_limit, Format.bytes(it)) },
    ).joinToString(" ")
  }
  val footer = listOfNotNull(stringResource(R.string.cloud_seeding_note), summary).joinToString("\n\n")
  Group(Modifier.readable(), stringResource(R.string.cloud_seeding), footer) {
    row {
      SwitchRow(stringResource(R.string.seed_from_cloud), seeding.isOn) { app.settings.setCloudSeeding(seeding.copy(isOn = it)) }
    }
    row {
      // A value from another device that isn't one of these is still shown.
      val choices = listOf(0L) + (CloudSeedingSettings.monthlyLimits + seeding.monthlyLimit).filter { it > 0 }.distinct().sorted()
      ChoiceRow(stringResource(R.string.cloud_read_limit), choices, seeding.monthlyLimit, { bytes ->
        if (bytes == 0L) stringResource(R.string.none) else Format.bytes(bytes)
      }, isEnabled = seeding.isOn) {
        app.settings.setCloudSeeding(seeding.copy(monthlyLimit = it))
      }
    }
  }
}
