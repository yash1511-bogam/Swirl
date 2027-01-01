package app.bitrig.swirl.ui.add

import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.ui.res.stringResource
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import app.bitrig.swirl.R
import app.bitrig.swirl.store.SaveLocation
import app.bitrig.swirl.ui.AddOptions
import app.bitrig.swirl.ui.AppModel
import app.bitrig.swirl.ui.parts.Group
import app.bitrig.swirl.ui.parts.SwitchRow

/**
 * What adding a torrent to the cloud asks besides the place: whether its files may be there already, and for a private
 * torrent, that nothing more is given back once they've arrived while seeding from the cloud is off. A magnet link doesn't
 * say yet whether it's private.
 */
@Composable
internal fun CloudAddRows(app: AppModel, options: AddOptions, isPrivate: Boolean, change: (AddOptions) -> Unit) {
  if (options.place !is SaveLocation.Cloud) return
  val settings by app.settings.state.collectAsStateWithLifecycle()
  Group {
    row {
      SwitchRow(stringResource(R.string.use_files_there), options.usesFilesThere, stringResource(R.string.use_files_there_note)) {
        change(options.copy(usesFilesThere = it))
      }
    }
  }
  if (isPrivate && !settings.cloudSeeding.isOn) Note(stringResource(R.string.private_cloud_warning), isWarning = true)
}
