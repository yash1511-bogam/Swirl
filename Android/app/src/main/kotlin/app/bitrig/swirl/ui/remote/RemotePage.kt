package app.bitrig.swirl.ui.remote

import android.Manifest
import android.os.Build
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import app.bitrig.swirl.R
import app.bitrig.swirl.engine.remote.KeyPin
import app.bitrig.swirl.engine.remote.PairedServer
import app.bitrig.swirl.engine.remote.PairingLink
import app.bitrig.swirl.engine.remote.RemoteEngine
import app.bitrig.swirl.engine.remote.RemoteException
import app.bitrig.swirl.engine.remote.RemotePairing
import app.bitrig.swirl.engine.remote.RemoteProtocol
import app.bitrig.swirl.engine.remote.RemoteRight
import app.bitrig.swirl.engine.remote.ServerAddress
import app.bitrig.swirl.engine.remote.ServerFinder
import app.bitrig.swirl.engine.remote.TlsLink
import app.bitrig.swirl.store.Tab
import app.bitrig.swirl.system.Format
import app.bitrig.swirl.system.Languages
import app.bitrig.swirl.system.Links
import app.bitrig.swirl.system.LocalNetwork
import app.bitrig.swirl.ui.AppModel
import app.bitrig.swirl.ui.parts.AlertDialog
import app.bitrig.swirl.ui.parts.Button
import app.bitrig.swirl.ui.parts.ChoiceRow
import app.bitrig.swirl.ui.parts.Group
import app.bitrig.swirl.ui.parts.InfoRow
import app.bitrig.swirl.ui.parts.LinkRow
import app.bitrig.swirl.ui.parts.ListPage
import app.bitrig.swirl.ui.parts.OutlinedTextField
import app.bitrig.swirl.ui.parts.Row
import app.bitrig.swirl.ui.parts.TextButton
import app.bitrig.swirl.ui.parts.readable
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withContext
import kotlinx.serialization.Serializable
import kotlinx.serialization.builtins.ListSerializer

/** A pairing link that the camera or another app handed over. Only kept in memory: its secret works once, and for five minutes. */
object PendingPairing {
  val link = MutableStateFlow<PairingLink?>(null)

  fun receive(app: AppModel, text: String) = app.openPairing(text)
}

/** A `swirl://pair` link, from the camera, the clipboard or a notification: it waits on the pairing page to be confirmed. */
fun AppModel.openPairing(text: String) {
  val link = PairingLink.parse(text)
  if (link == null) {
    news.tryEmit(localized.getString(R.string.remote_invalid_invitation))
    return
  }
  PendingPairing.link.value = link
  show(Tab.settings, "remote/pair")
}

/** "remote", "remote/pair" and "remote/server/<id>": the paired servers, pairing a new one, and one server. */
@Composable
fun RemotePage(app: AppModel, rest: String, back: () -> Unit) = when {
  rest == "pair" -> PairingPage(app, back)
  rest.startsWith("server/") -> ServerPage(app, rest.substringAfter('/'), back)
  else -> ServersPage(app, back)
}

@Composable
private fun ServersPage(app: AppModel, back: () -> Unit) {
  val remote = app.swirl.remote
  val servers by remote.servers.collectAsStateWithLifecycle()
  val chosen by remote.chosen.collectAsStateWithLifecycle()
  val states by remote.states.collectAsStateWithLifecycle()
  ListPage(stringResource(R.string.remote_control), back) {
    item("servers") {
      Group(Modifier.readable(), stringResource(R.string.remote_servers), stringResource(R.string.remote_what_works_from_afar)) {
        row { Row(stringResource(R.string.this_device), icon = R.drawable.ic_phone, end = { if (chosen == null) Text(stringResource(R.string.remote_chosen), color = MaterialTheme.colorScheme.primary) }) }
        servers.forEach { server ->
          row { LinkRow(server.name.ifBlank { stringResource(R.string.unknown) }, statusWords(states[server.id], server.id == chosen), R.drawable.ic_connection) { app.open("remote/server/${server.id}") } }
        }
        row { LinkRow(stringResource(R.string.remote_add_server), icon = R.drawable.ic_add) { app.open("remote/pair") } }
      }
    }
    item("outside") { Note(stringResource(R.string.remote_outside_home)) }
  }
}

/** Words below the groups, where there's nothing to choose. */
@Composable
private fun Note(text: String) =
  Text(text, Modifier.readable().padding(horizontal = 16.dp, vertical = 8.dp), color = MaterialTheme.colorScheme.onSurfaceVariant, style = MaterialTheme.typography.bodySmall)

/** What finding servers nearby does, or why remote control's way doesn't let it look now. The address can be typed either way. */
@Composable
private fun nearbyWords(search: ServerFinder.Search): String = when (search) {
  ServerFinder.Search.Idle, ServerFinder.Search.Looking -> stringResource(R.string.remote_searching)
  ServerFinder.Search.NeedsAndroid13 -> stringResource(R.string.remote_nearby_needs_android_13)
  ServerFinder.Search.ThroughProxy -> stringResource(R.string.remote_nearby_through_proxy)
  is ServerFinder.Search.Waiting -> search.message ?: stringResource(R.string.route_waits)
  ServerFinder.Search.Off -> stringResource(R.string.remote_nearby_off)
}

@Serializable
private data class PairedDevice(
  val id: String, val name: String = "", val system: String = "", val rights: RemoteRight = RemoteRight.look, val isConnected: Boolean = false, val isThis: Boolean = false,
  /** Seconds since 1970. The server never sends a device's key. */
  val lastUsed: Double? = null,
)

@Composable
private fun ServerPage(app: AppModel, id: String, back: () -> Unit) {
  val remote = app.swirl.remote
  val servers by remote.servers.collectAsStateWithLifecycle()
  val chosen by remote.chosen.collectAsStateWithLifecycle()
  val states by remote.states.collectAsStateWithLifecycle()
  val server = servers.firstOrNull { it.id == id }
  val scope = rememberCoroutineScope()
  var isForgetting by remember { mutableStateOf(false) }
  var devices by remember { mutableStateOf<List<PairedDevice>?>(null) }
  val isChosen = server != null && server.id == chosen
  // Only the server that's shown answers calls, and only a device that may manage it may see who else is paired.
  LaunchedEffect(isChosen, server?.rights, states[id]?.status) {
    devices = null
    if (!isChosen || server.rights != RemoteRight.manage) return@LaunchedEffect
    devices = runCatching { app.swirl.call(ListSerializer(PairedDevice.serializer()), "remote.devices") }.getOrNull()
  }
  // Shown at once, and as the server has it again either way.
  fun change(method: String, vararg arguments: Pair<String, Any?>, shown: (List<PairedDevice>) -> List<PairedDevice>) {
    devices = devices?.let(shown)
    scope.launch {
      runCatching { app.swirl.call(method, *arguments) }.onFailure { problem ->
        if (problem is CancellationException) throw problem
        app.news.tryEmit(problem.localizedMessage ?: problem.toString())
      }
      devices = runCatching { app.swirl.call(ListSerializer(PairedDevice.serializer()), "remote.devices") }.getOrNull()
    }
  }
  if (server == null) return ListPage(stringResource(R.string.remote_control), back) {}
  ListPage(server.name.ifBlank { stringResource(R.string.unknown) }, back) {
    item("state") {
      Group(Modifier.readable()) {
        row { InfoRow(stringResource(R.string.remote_connection), statusWords(states[id], isChosen)) }
        row { InfoRow(stringResource(R.string.remote_rights), stringResource(RemoteEngine.rightName(server.rights))) }
        if (server.version.isNotBlank()) row { InfoRow(stringResource(R.string.remote_server_version), server.version) }
        server.lastConnected?.let { row { InfoRow(stringResource(R.string.remote_last_connected), Format.moment(it / 1000.0)) } }
        row {
          if (isChosen) LinkRow(stringResource(R.string.remote_show_this_device), icon = R.drawable.ic_phone) { remote.choose(null) }
          else LinkRow(stringResource(R.string.remote_show_server), icon = R.drawable.ic_connection) {
            remote.choose(server.id)
            app.show(Tab.transfers)
          }
        }
      }
    }
    item("key") {
      Group(Modifier.readable(), stringResource(R.string.remote_key), stringResource(R.string.remote_key_detail)) {
        row { Row(KeyPin.fromHex(server.key)?.let(KeyPin::shown).orEmpty()) }
        if (server.addresses.isNotEmpty()) row { Row(stringResource(R.string.remote_addresses), detail = server.addresses.joinToString("\n")) }
      }
    }
    devices?.let { list ->
      item("devices") {
        Group(Modifier.readable(), stringResource(R.string.remote_devices)) {
          list.forEach { device ->
            row {
              val use = when {
                device.isConnected -> stringResource(R.string.connected)
                device.lastUsed != null -> stringResource(R.string.remote_last_used, Format.moment(device.lastUsed))
                else -> ""
              }
              // The others' rights are in the row below.
              val right = if (device.isThis) stringResource(RemoteEngine.rightName(device.rights)) else ""
              Row(device.name.ifBlank { stringResource(R.string.unknown) }, detail = listOf(device.system, right, use).filter { it.isNotBlank() }.joinToString(" · "), end = {
                if (device.isThis) Text(stringResource(R.string.remote_this_phone), color = MaterialTheme.colorScheme.onSurfaceVariant)
                else TextButton({ change("remote.removeDevice", "id" to device.id) { all -> all.filter { it.id != device.id } } }) { Text(stringResource(R.string.remove)) }
              })
            }
            // Taking away its own right to manage would lock this phone out of this list.
            if (!device.isThis) row {
              ChoiceRow(
                stringResource(R.string.remote_rights_of, device.name.ifBlank { stringResource(R.string.unknown) }), RemoteRight.entries, device.rights, { stringResource(RemoteEngine.rightName(it)) },
              ) { right ->
                if (right != device.rights) change("remote.setRights", "id" to device.id, "rights" to right.name) { all -> all.map { if (it.id == device.id) it.copy(rights = right) else it } }
              }
            }
          }
        }
      }
    }
    item("forget") { Group(Modifier.readable(), footer = stringResource(R.string.remote_forget_detail)) { row { LinkRow(stringResource(R.string.remote_forget), icon = R.drawable.ic_connection) { isForgetting = true } } } }
  }
  if (isForgetting) {
    AlertDialog(
      { isForgetting = false },
      {
        TextButton({
          isForgetting = false
          scope.launch {
            val hasLeft = remote.forget(server.id)
            if (!hasLeft) app.news.tryEmit(app.localized.getString(R.string.remote_forgot_here))
            back()
          }
        }) { Text(stringResource(R.string.remove)) }
      },
      dismissButton = { TextButton({ isForgetting = false }) { Text(stringResource(R.string.cancel)) } },
      title = { Text(stringResource(R.string.remote_forget)) },
      text = { Text(stringResource(R.string.remote_forget_detail)) },
    )
  }
}

@Composable
private fun PairingPage(app: AppModel, back: () -> Unit) {
  val context = LocalContext.current
  val remote = app.swirl.remote
  val pending by PendingPairing.link.collectAsStateWithLifecycle()
  val found by remote.finder.found.collectAsStateWithLifecycle()
  val search by remote.finder.search.collectAsStateWithLifecycle()
  val scope = rememberCoroutineScope()
  var address by rememberSaveable { mutableStateOf("") }
  var code by rememberSaveable { mutableStateOf("") }
  var isPairing by remember { mutableStateOf(false) }
  var problem by remember { mutableStateOf<String?>(null) }
  var isAllowed by remember { mutableStateOf(LocalNetwork.isAllowed(context)) }
  val asks = rememberLauncherForActivityResult(ActivityResultContracts.RequestPermission()) { isAllowed = it }
  // Servers are looked for only while this page is open.
  DisposableEffect(isAllowed) {
    if (isAllowed) remote.finder.start()
    onDispose { if (isAllowed) remote.finder.stop() }
  }
  val canPair = Build.VERSION.SDK_INT >= 31

  fun finish(paired: PairedServer) {
    PendingPairing.link.value = null
    remote.paired(paired)
    app.news.tryEmit(app.localized.getString(R.string.remote_paired_with, paired.name))
    app.show(Tab.transfers)
  }

  fun pair(work: () -> PairedServer) {
    if (isPairing) return
    isPairing = true
    problem = null
    scope.launch {
      try {
        finish(withContext(Dispatchers.IO) { work() })
      } catch (e: CancellationException) {
        throw e
      } catch (e: RemoteException) {
        problem = e.words(Languages.wrap(context))
      } catch (e: Exception) {
        problem = e.localizedMessage ?: e.toString()
      } finally {
        isPairing = false
      }
    }
  }

  ListPage(stringResource(R.string.remote_pair_title), back) {
    if (!canPair) item("android") { Note(stringResource(R.string.remote_needs_android_12)) }
    pending?.let { link ->
      item("link") {
        Group(Modifier.readable(), stringResource(R.string.remote_pair_question, link.name.ifBlank { stringResource(R.string.unknown) }), stringResource(R.string.remote_pair_detail, KeyPin.shown(link.server))) {
          row {
            Row(stringResource(R.string.remote_pair), end = {
              Button({ pair { RemotePairing.pair(link, remote.me, TlsLink, { name -> runBlocking { remote.finder.address(name) } }) } }, enabled = canPair && !isPairing) {
                Text(stringResource(if (isPairing) R.string.remote_pairing else R.string.remote_pair))
              }
            })
          }
          row { LinkRow(stringResource(R.string.cancel)) { PendingPairing.link.value = null } }
        }
      }
    }
    item("scan") {
      Group(Modifier.readable(), stringResource(R.string.remote_scan), stringResource(R.string.remote_scan_detail)) {
        row {
          LinkRow(stringResource(R.string.remote_paste_link), icon = R.drawable.ic_paste) {
            val text = Links.clipboard(context)
            if (text != null) app.openPairing(text) else app.news.tryEmit(app.localized.getString(R.string.nothing_to_paste))
          }
        }
      }
    }
    item("code") {
      val isCodeReady = RemotePairing.normalize(code) != null && ServerAddress.parse(address, RemoteProtocol.DEFAULT_PORT) != null
      Group(Modifier.readable(), stringResource(R.string.remote_type_code), stringResource(if (RemotePairing.canPairByCode) R.string.remote_code_detail else R.string.remote_code_needs_engine)) {
        row {
          Column(Modifier.padding(16.dp), Arrangement.spacedBy(12.dp)) {
            OutlinedTextField(address, { address = it.take(300) }, Modifier.fillMaxWidth(), label = { Text(stringResource(R.string.remote_address)) }, singleLine = true,
              keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Uri))
            OutlinedTextField(code, { code = it.take(20) }, Modifier.fillMaxWidth(), label = { Text(stringResource(R.string.remote_code)) }, singleLine = true,
              keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.NumberPassword))
            Button({
              val target = ServerAddress.parse(address, RemoteProtocol.DEFAULT_PORT) ?: return@Button
              pair { RemotePairing.pair(code, target, remote.me, TlsLink) }
            }, Modifier.fillMaxWidth(), enabled = canPair && isCodeReady && !isPairing && RemotePairing.canPairByCode) {
              Text(stringResource(if (isPairing) R.string.remote_pairing else R.string.remote_pair))
            }
          }
        }
      }
    }
    problem?.let { words ->
      item("problem") {
        Text(words, Modifier.readable().padding(horizontal = 16.dp).semantics { liveRegion = LiveRegionMode.Assertive }, color = MaterialTheme.colorScheme.error, style = MaterialTheme.typography.bodyMedium)
      }
    }
    item("nearby") {
      Group(Modifier.readable(), stringResource(R.string.remote_found_nearby), if (isAllowed) nearbyWords(search) else null) {
        if (!isAllowed && Build.VERSION.SDK_INT >= 37) {
          row { LinkRow(stringResource(R.string.remote_allow_local_network), icon = R.drawable.ic_wifi) { asks.launch(Manifest.permission.ACCESS_LOCAL_NETWORK) } }
        }
        found.forEach { server ->
          val known = remote.servers.value.firstOrNull { server.id != null && it.key.startsWith(server.id) }
          row {
            LinkRow(server.name, if (known != null) stringResource(R.string.remote_already_paired) else server.address.toString(), R.drawable.ic_connection, isEnabled = server.speaksOurs) {
              address = server.address.toString()
            }
          }
        }
      }
    }
  }
}
