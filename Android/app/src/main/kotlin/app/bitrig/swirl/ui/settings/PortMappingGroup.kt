package app.bitrig.swirl.ui.settings

import android.Manifest
import android.os.Build
import android.text.format.DateUtils
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.material3.MaterialTheme
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import app.bitrig.swirl.R
import app.bitrig.swirl.engine.PortMappingState
import app.bitrig.swirl.store.EngineSettings
import app.bitrig.swirl.system.LocalNetwork
import app.bitrig.swirl.ui.AppModel
import app.bitrig.swirl.ui.parts.ActionIcon
import app.bitrig.swirl.ui.parts.Group
import app.bitrig.swirl.ui.parts.InfoRow
import app.bitrig.swirl.ui.parts.Row
import app.bitrig.swirl.ui.parts.SwitchRow
import app.bitrig.swirl.ui.parts.readable
import app.bitrig.swirl.ui.theme.LocalStatusColors

/** Port forwarding on the Connection page: the switch, what the router said, and what to do when it didn't work. */
@Composable
fun PortMappingGroup(app: AppModel) {
  val settings by app.settings.state.collectAsStateWithLifecycle()
  val state by app.transfers.state.collectAsStateWithLifecycle()
  val context = LocalContext.current
  val status = LocalStatusColors.current
  val mapping = state.statistics.portMapping
  // While a server is shown, all of this is the server's: its switch asks nothing of this phone's local network, and it tries again by itself.
  val chosen by app.swirl.remote.chosen.collectAsStateWithLifecycle()
  val isServer = chosen != null
  // Asking the router also waits for the local network step in setup, so this shows whether it's really on.
  val isOn = portMappingIsOn(settings.portMapping, settings.localNetworkRequested, isServer)
  // From Android 17 on, nothing reaches the router without the permission for the local network.
  var mayReachRouter by remember { mutableStateOf(LocalNetwork.isAllowed(context)) }
  val ask = rememberLauncherForActivityResult(ActivityResultContracts.RequestPermission()) { mayReachRouter = it }
  val showsVPN = mapping.showsVPNChoice || settings.portMappingInVPN
  val footer = listOfNotNull(
    mapping.details.takeIf { isOn },
    stringResource(R.string.vpn_port_note).takeIf { isOn && showsVPN },
    stringResource(R.string.port_forwarding_note),
  ).joinToString("\n\n")
  // On a server, "Try Again" asks its router, which a device that manages it may have it do. It tries again by itself, too.
  val mayRetry = !isServer || mayChangeSettings(app)
  Group(Modifier.readable(), stringResource(R.string.port_forwarding), footer) {
    row {
      SwitchRow(stringResource(R.string.open_port_on_router), isOn) { app.settings.set(*portMappingChange(it, settings.localNetworkRequested, isServer)) }
    }
    if (isOn) {
      // Only Android 17 and later ask for the local network, and lint has to see that here.
      if (!isServer && !mayReachRouter && Build.VERSION.SDK_INT >= 37) {
        row {
          Row(stringResource(R.string.router_needs_permission), icon = R.drawable.ic_warning, iconColor = status.warning) {
            ActionIcon(R.drawable.ic_router, stringResource(R.string.allow)) { ask.launch(Manifest.permission.ACCESS_LOCAL_NETWORK) }
          }
        }
      }
      row {
        val color = if (mapping.isOpen) status.upload else if (mapping.phase == "failed") status.warning else MaterialTheme.colorScheme.onSurfaceVariant
        Row(mapping.summary.ifEmpty { stringResource(R.string.not_open) }, icon = icon(mapping), iconColor = color)
      }
      if (mapping.isOpen) {
        mapping.endpoint?.let { row { InfoRow(stringResource(R.string.outside_address), it) } }
        mapping.transports?.let { row { InfoRow(stringResource(R.string.open_for), it) } }
        (mapping.routerName ?: mapping.routerAddress)?.let { row { InfoRow(stringResource(R.string.router), it) } }
        mapping.foundBy?.let {
          row { InfoRow(stringResource(R.string.found), stringResource(if (it == "search") R.string.found_by_search else R.string.found_directly)) }
        }
        if (mapping.isPermanent || mapping.renewsAt != null) {
          row {
            val renewal = if (mapping.isPermanent) stringResource(R.string.removed_when_quitting) else relative(mapping.renewsAt ?: 0.0)
            InfoRow(stringResource(R.string.renews), renewal)
          }
        }
        mapping.ipv6Summary?.let { row { InfoRow("IPv6", it) } }
      }
      if (showsVPN) {
        row { SwitchRow(stringResource(R.string.ask_vpn_for_port), settings.portMappingInVPN) { app.settings.set(EngineSettings::portMappingInVPN, it) } }
      }
      val retriesAt = mapping.nextTry?.takeIf { mapping.phase == "failed" }
      row {
        val next = retriesAt?.let { stringResource(R.string.tries_again, relative(it)) }
        val canTry = mapping.phase != "working" && mapping.phase != "idle" && mayRetry
        Row(stringResource(R.string.try_again), detail = next, isEnabled = canTry) {
          ActionIcon(R.drawable.ic_refresh, stringResource(R.string.try_again), isEnabled = canTry) { app.swirl.stores.perform { call("portMapping.retry") } }
        }
      }
    }
  }
}

/** Whether the switch shows on: this phone's asks the router only once setup allowed the local network, and a server's is its own. */
internal fun portMappingIsOn(portMapping: Boolean, localNetworkRequested: Boolean, isServer: Boolean) = portMapping && (isServer || localNetworkRequested)

/** What the switch changes: a server's switch asks nothing of this phone's local network, so only this phone's turns that step on too. */
internal fun portMappingChange(on: Boolean, localNetworkRequested: Boolean, isServer: Boolean): Array<Pair<String, Any?>> =
  if (isServer) arrayOf("portMapping" to on) else arrayOf("portMapping" to on, "localNetworkRequested" to (on || localNetworkRequested))

private fun icon(mapping: PortMappingState) = when (mapping.phase) {
  "open" -> R.drawable.ic_check_circle
  "failed" -> R.drawable.ic_warning
  "working" -> R.drawable.ic_sync
  else -> R.drawable.ic_pause_circle
}

/** "In 59 minutes", in the person's language. */
private fun relative(seconds: Double): String =
  DateUtils.getRelativeTimeSpanString((seconds * 1000).toLong(), System.currentTimeMillis(), DateUtils.MINUTE_IN_MILLIS).toString()
