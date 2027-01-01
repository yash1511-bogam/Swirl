package app.bitrig.swirl.ui.add

import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.res.stringResource
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import app.bitrig.swirl.R
import app.bitrig.swirl.engine.CloudAccount
import app.bitrig.swirl.engine.CloudLocation
import app.bitrig.swirl.store.SaveLocation
import app.bitrig.swirl.ui.AddOptions
import app.bitrig.swirl.ui.AppModel
import app.bitrig.swirl.ui.parts.Group
import app.bitrig.swirl.ui.parts.LinkRow
import app.bitrig.swirl.ui.parts.logo

/**
 * More cloud folders that get a new transfer's files too: straight from the download next to a cloud folder, or as a
 * copy of what's saved on this device. Tapping one that's chosen takes it away again.
 */
@Composable
fun AlsoSendTo(app: AppModel, options: AddOptions, change: (AddOptions) -> Unit) {
  val cloud by app.swirl.cloud.state.collectAsStateWithLifecycle()
  var browsing by remember { mutableStateOf<CloudAccount?>(null) }
  if (cloud.usable.isEmpty()) return
  val first = (options.place as? SaveLocation.Cloud)?.location
  val footer = when {
    options.alsoSendTo.isEmpty() -> null
    first == null -> stringResource(R.string.also_send_copy_note)
    else -> stringResource(R.string.also_send_same_note)
  }
  val remove = stringResource(R.string.remove_place)
  Group(title = stringResource(R.string.also_send_to), footer = footer) {
    options.alsoSendTo.forEach { place ->
      row {
        val name = placeName(app, SaveLocation.Cloud(place))
        LinkRow(name, remove, R.drawable.ic_cloud) { change(options.copy(alsoSendTo = options.alsoSendTo - place)) }
      }
    }
    // A group has room for eight places, the first one included.
    if (options.alsoSendTo.size < 7) cloud.usable.forEach { account ->
      row { LinkRow(account.name, stringResource(R.string.add_cloud_folder), account.provider.logo, iconColor = Color.Unspecified) { browsing = account } }
    }
  }
  browsing?.let { account ->
    CloudFolderSheet(app, account, "", { browsing = null }) { path ->
      browsing = null
      val place = CloudLocation(account.id, path)
      if (place != first && place !in options.alsoSendTo) change(options.copy(alsoSendTo = options.alsoSendTo + place))
    }
  }
}
