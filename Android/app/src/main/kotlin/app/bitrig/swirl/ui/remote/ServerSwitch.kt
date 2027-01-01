package app.bitrig.swirl.ui.remote

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import app.bitrig.swirl.R
import app.bitrig.swirl.engine.remote.RemoteEngine
import app.bitrig.swirl.engine.remote.RemoteRight
import app.bitrig.swirl.engine.remote.RemoteStatus
import app.bitrig.swirl.engine.remote.ServerState
import app.bitrig.swirl.system.Format
import app.bitrig.swirl.system.Languages
import app.bitrig.swirl.ui.AppModel
import app.bitrig.swirl.ui.parts.ActionIcon
import app.bitrig.swirl.ui.parts.Card
import app.bitrig.swirl.ui.parts.DropdownMenu
import app.bitrig.swirl.ui.parts.DropdownMenuItem
import app.bitrig.swirl.ui.parts.TextButton

/** The switch between this device and every paired server, at the top of the transfers in both looks. Only there once a server is paired. */
@Composable
fun ServerSwitchButton(app: AppModel) {
  val remote = app.swirl.remote
  val servers by remote.servers.collectAsStateWithLifecycle()
  val chosen by remote.chosen.collectAsStateWithLifecycle()
  val states by remote.states.collectAsStateWithLifecycle()
  if (servers.isEmpty()) return
  var isOpen by remember { mutableStateOf(false) }
  val shownName = servers.firstOrNull { it.id == chosen }?.name ?: stringResource(R.string.this_device)
  val colors = MaterialTheme.colorScheme
  Box {
    ActionIcon(
      if (chosen == null) R.drawable.ic_phone else R.drawable.ic_connection, stringResource(R.string.remote_showing, shownName),
      color = if (chosen == null) colors.onSurfaceVariant else colors.primary,
    ) { isOpen = true }
    DropdownMenu(isOpen, { isOpen = false }) {
      DropdownMenuItem(
        { Text(stringResource(R.string.this_device)) }, {
          isOpen = false
          remote.choose(null)
        }, leadingIcon = { Icon(painterResource(R.drawable.ic_phone), null) }, trailingIcon = { if (chosen == null) Chosen() },
      )
      servers.forEach { server ->
        DropdownMenuItem(
          {
            Column {
              Text(server.name.ifBlank { stringResource(R.string.unknown) })
              Text(statusWords(states[server.id], server.id == chosen), color = colors.onSurfaceVariant, style = MaterialTheme.typography.bodySmall)
            }
          },
          {
            isOpen = false
            remote.choose(server.id)
          },
          leadingIcon = { Icon(painterResource(R.drawable.ic_connection), null) }, trailingIcon = { if (server.id == chosen) Chosen() },
        )
      }
      DropdownMenuItem({ Text(stringResource(R.string.remote_control_dots)) }, {
        isOpen = false
        app.open("remote")
      }, leadingIcon = { Icon(painterResource(R.drawable.ic_add), null) })
    }
  }
}

@Composable
private fun Chosen() = Icon(painterResource(R.drawable.ic_line_check_circle), stringResource(R.string.remote_chosen), Modifier.size(20.dp), MaterialTheme.colorScheme.primary)

/**
 * What this device may do with what the screens show: everything with its own transfers, and only what its rights allow on a server
 * that's shown, so that menus offer nothing the server would refuse. One it doesn't know any more gets the least.
 */
@Composable
fun shownRight(app: AppModel): RemoteRight {
  val remote = app.swirl.remote
  val chosen by remote.chosen.collectAsStateWithLifecycle()
  val servers by remote.servers.collectAsStateWithLifecycle()
  val id = chosen ?: return RemoteRight.manage
  return servers.firstOrNull { it.id == id }?.rights ?: RemoteRight.look
}

/** How a server's connection is, in a few words. */
@Composable
fun statusWords(state: ServerState?, isChosen: Boolean): String = when (val status = state?.status) {
  RemoteStatus.Connected -> stringResource(R.string.connected)
  RemoteStatus.Connecting -> stringResource(R.string.remote_connecting)
  is RemoteStatus.Waiting -> stringResource(R.string.remote_trying_again)
  is RemoteStatus.Ended -> status.problem.words(Languages.wrap(LocalContext.current))
  RemoteStatus.Stopped, null -> stringResource(if (isChosen) R.string.remote_connecting else R.string.remote_not_connected)
}

/**
 * Above the transfers while a server is shown: which one, and, while it isn't connected, that what's shown is what it last said, from
 * when, and why there's no connection. It's said again to TalkBack when it changes.
 * @param modifier Where it is, with the room around it, which is different in the two looks.
 */
@Composable
fun RemoteBanner(app: AppModel, modifier: Modifier = Modifier) {
  val remote = app.swirl.remote
  val chosen by remote.chosen.collectAsStateWithLifecycle()
  val servers by remote.servers.collectAsStateWithLifecycle()
  val states by remote.states.collectAsStateWithLifecycle()
  val server = servers.firstOrNull { it.id == chosen } ?: return
  val state = states[server.id]
  val isCurrent = state?.status == RemoteStatus.Connected && state.isFresh
  val colors = MaterialTheme.colorScheme
  val detail = when {
    isCurrent -> stringResource(R.string.remote_rights_here, stringResource(RemoteEngine.rightName(server.rights)))
    state?.savedAt != null -> stringResource(R.string.remote_state_old, Format.agoInside(state.savedAt / 1000.0)) + " " + statusWords(state, true)
    else -> statusWords(state, true)
  }
  Card(modifier) {
    Row(Modifier.padding(horizontal = 16.dp, vertical = 10.dp), Arrangement.spacedBy(12.dp), Alignment.CenterVertically) {
      Icon(painterResource(R.drawable.ic_connection), null, Modifier.size(22.dp), if (isCurrent) colors.primary else colors.outline)
      // Only the words are announced together, so that the button beside them stays a button for TalkBack.
      Column(Modifier.weight(1f).semantics(mergeDescendants = true) { liveRegion = LiveRegionMode.Polite }) {
        Text(server.name, style = MaterialTheme.typography.titleSmall)
        Text(detail, color = colors.onSurfaceVariant, style = MaterialTheme.typography.bodySmall)
      }
      if (state?.status is RemoteStatus.Ended) TextButton({ app.open("remote/server/${server.id}") }) { Text(stringResource(R.string.remote_details)) }
      else TextButton({ remote.choose(null) }) { Text(stringResource(R.string.this_device)) }
    }
  }
}
