package app.bitrig.swirl.ui.settings

import androidx.annotation.StringRes
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import app.bitrig.swirl.R
import app.bitrig.swirl.engine.peerTransports
import app.bitrig.swirl.store.EngineSettings
import app.bitrig.swirl.system.Format
import app.bitrig.swirl.ui.AppModel
import app.bitrig.swirl.ui.parts.ChoiceRow
import app.bitrig.swirl.ui.parts.Group
import app.bitrig.swirl.ui.parts.InfoRow
import app.bitrig.swirl.ui.parts.Row
import app.bitrig.swirl.ui.parts.readable
import app.bitrig.swirl.ui.theme.LocalStatusColors

/** How Swirl connects to peers, on the Advanced page: TCP and uTP side by side, uTP first, or TCP alone, and what stands in uTP's way now. */
@Composable
fun PeerConnectionsGroup(app: AppModel) {
  val settings by app.settings.state.collectAsStateWithLifecycle()
  val state by app.transfers.state.collectAsStateWithLifecycle()
  val colors = LocalStatusColors.current
  val utp = state.statistics.utp
  val holepunch = state.statistics.holepunch
  val usesUTP = settings.peerTransport != "onlyTCP"
  val footer = listOfNotNull(
    stringResource(R.string.tcp_held_back).takeIf { usesUTP && utp.holdsBackTCP },
    stringResource(R.string.utp_note),
  ).joinToString("\n\n")
  Group(Modifier.readable(), stringResource(R.string.peer_connections), footer) {
    row {
      ChoiceRow(stringResource(R.string.connect_by), peerTransports, settings.peerTransport, { stringResource(transportName(it)) }, icon = R.drawable.ic_connection) {
        app.settings.set(EngineSettings::peerTransport, it)
      }
    }
    if (usesUTP) {
      val problem = utp.problem
      if (problem != null) {
        row {
          Row(
            stringResource(if (utp.isWaiting) R.string.utp_waiting else R.string.utp_off), detail = problem,
            icon = if (utp.isWaiting) R.drawable.ic_schedule else R.drawable.ic_warning, iconColor = colors.warning)
        }
      } else {
        row { InfoRow(stringResource(R.string.utp_connections), Format.number(utp.connections), icon = R.drawable.ic_group) }
        // Whether peers behind closed routers can be met halfway, as on the other systems.
        val holepunchProblem = holepunch.problem
        if (holepunchProblem != null) {
          row {
            Row(stringResource(R.string.holepunch_off), detail = holepunchProblem, icon = R.drawable.ic_warning, iconColor = colors.warning)
          }
        } else {
          row { InfoRow(stringResource(R.string.holepunch_met), Format.number(holepunch.connected), icon = R.drawable.ic_router) }
        }
      }
    }
  }
}

@StringRes
private fun transportName(mode: String) = when (mode) {
  "preferUTP" -> R.string.prefer_utp
  "onlyTCP" -> R.string.only_tcp
  else -> R.string.tcp_and_utp
}
