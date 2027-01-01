package app.bitrig.swirl.ui.detail

import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.CustomAccessibilityAction
import androidx.compose.ui.semantics.customActions
import androidx.compose.ui.semantics.semantics
import app.bitrig.swirl.R
import app.bitrig.swirl.engine.Peer
import app.bitrig.swirl.engine.host
import app.bitrig.swirl.ui.AppModel
import app.bitrig.swirl.ui.parts.DropdownMenu
import app.bitrig.swirl.ui.parts.DropdownMenuItem

/**
 * "Ban for a day" and "Ban for good" when a peer is held, and as actions for TalkBack: the address is kept away from every transfer.
 * The bans are the shown device's own: a server bans its peer for a device that may control it there.
 */
@Composable
fun PeerBanBox(app: AppModel, torrentId: String, peer: Peer, content: @Composable () -> Unit) {
  val host = peer.host ?: return content()
  if (!transferRights(app).controls) return content()
  var hasMenu by remember { mutableStateOf(false) }
  val forADay = stringResource(R.string.ban_for_a_day)
  val forGood = stringResource(R.string.ban_for_good)
  fun ban(isForADay: Boolean) = app.swirl.stores.perform { call("ban.add", "host" to host, "forADay" to isForADay, "id" to torrentId) }
  Box(
    Modifier.fillMaxWidth().combinedClickable(onLongClick = { hasMenu = true }) { hasMenu = true }
      .semantics { customActions = listOf(CustomAccessibilityAction(forADay) { ban(true); true }, CustomAccessibilityAction(forGood) { ban(false); true }) }) {
    content()
    DropdownMenu(hasMenu, { hasMenu = false }, shape = MaterialTheme.shapes.large) {
      DropdownMenuItem({ Text(forADay) }, { hasMenu = false; ban(true) }, leadingIcon = { Icon(painterResource(R.drawable.ic_shield), null) })
      DropdownMenuItem(
        { Text(forGood, color = MaterialTheme.colorScheme.error) }, { hasMenu = false; ban(false) },
        leadingIcon = { Icon(painterResource(R.drawable.ic_cancel), null, tint = MaterialTheme.colorScheme.error) })
    }
  }
}
