package app.bitrig.swirl.ui.detail

import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.ui.res.stringResource
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import app.bitrig.swirl.R
import app.bitrig.swirl.engine.remote.RemoteRight
import app.bitrig.swirl.ui.AppModel
import app.bitrig.swirl.ui.remote.shownRight

/**
 * What this device may do with a transfer on its page: everything with its own, and with a server's only what its rights there allow,
 * so that the page offers nothing the server would refuse. The page sets `LocalMayChange` to `controls`, which its switches, choices and
 * steps follow by themselves; its buttons and menu items ask these.
 * @property isHere Whether the transfer is this device's own, for what only ever acts on this device. A server's bans and its trackers in every
 * transfer are its own, which `controls` and `manages` offer.
 */
internal data class TransferRights(val controls: Boolean, val manages: Boolean, val isHere: Boolean) {
  companion object {
    /** @param right What this device may do on the server that's shown, or null while this device's own transfers are. */
    fun of(right: RemoteRight?) =
      if (right == null) TransferRights(controls = true, manages = true, isHere = true)
      else TransferRights(right >= RemoteRight.control, right >= RemoteRight.manage, isHere = false)
  }
}

@Composable
internal fun transferRights(app: AppModel): TransferRights {
  val right = shownRight(app)
  val chosen by app.swirl.remote.chosen.collectAsStateWithLifecycle()
  return TransferRights.of(right.takeIf { chosen != null })
}

/** Why nothing on the page can be changed, while this device may only look at the server's transfers. Null where it can change them. */
@Composable
internal fun lookOnlyWords(app: AppModel, rights: TransferRights): String? =
  if (rights.controls) null else stringResource(R.string.remote_transfers_look_only, app.swirl.remote.chosenServer?.name.orEmpty())
