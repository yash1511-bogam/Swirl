package app.bitrig.swirl.ui.settings

import androidx.compose.foundation.lazy.LazyListScope
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import app.bitrig.swirl.R
import app.bitrig.swirl.engine.CloudTransferSettings
import app.bitrig.swirl.system.Format
import app.bitrig.swirl.ui.AppModel
import app.bitrig.swirl.ui.parts.ChoiceRow
import app.bitrig.swirl.ui.parts.Group
import app.bitrig.swirl.ui.parts.readable

/** Between downloading and uploading to the cloud, on the Downloads page: the buffer on this device and the limit for uploads. */
fun LazyListScope.cloudTransferItems(app: AppModel) {
  // They're the server's while one is shown.
  item { ServerSettings(app) { CloudTransferGroup(app) } }
}

@Composable
private fun CloudTransferGroup(app: AppModel) {
  val settings by app.settings.state.collectAsStateWithLifecycle()
  val cloud = settings.cloudTransfers
  val note = stringResource(
    when (cloud.buffer) {
      "off" -> R.string.cloud_buffer_off_note
      "size" -> R.string.cloud_buffer_size_note
      else -> R.string.cloud_buffer_automatic_note
    })
  Group(Modifier.readable(), stringResource(R.string.cloud_transfers), note + "\n\n" + stringResource(R.string.cloud_limit_note)) {
    row {
      ChoiceRow(stringResource(R.string.cloud_buffer), CloudTransferSettings.buffers, cloud.buffer, { stringResource(bufferName(it)) }) {
        app.settings.setCloudTransfers(cloud.copy(buffer = it))
      }
    }
    if (cloud.buffer == "size") {
      row {
        // A value from another device that isn't one of these is still shown.
        val choices = (CloudTransferSettings.sizes + cloud.size).distinct().sorted()
        ChoiceRow(stringResource(R.string.cloud_buffer_size), choices, cloud.size, { Format.bytes(it) }) {
          app.settings.setCloudTransfers(cloud.copy(size = it))
        }
      }
    }
    row {
      val choices = listOf<Int?>(null) + (CloudTransferSettings.uploadLimits + listOfNotNull(cloud.uploadLimit)).distinct().sorted()
      ChoiceRow(stringResource(R.string.cloud_upload_limit), choices, cloud.uploadLimit, { rate ->
        if (rate == null) stringResource(R.string.none) else Format.rate(rate.toDouble())
      }) {
        app.settings.setCloudTransfers(cloud.copy(uploadLimit = it))
      }
    }
  }
}

private fun bufferName(mode: String) = when (mode) {
  "off" -> R.string.off
  "size" -> R.string.cloud_buffer_set_size
  else -> R.string.automatic
}
