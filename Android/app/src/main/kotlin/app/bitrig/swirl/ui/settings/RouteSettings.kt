package app.bitrig.swirl.ui.settings

import android.content.Intent
import android.provider.Settings
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.lazy.LazyListScope
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.text.input.TextFieldState
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.autofill.ContentType
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentType
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import app.bitrig.swirl.R
import app.bitrig.swirl.engine.EngineClient
import app.bitrig.swirl.engine.NetworkChoice
import app.bitrig.swirl.engine.ProxyServer
import app.bitrig.swirl.engine.RouteChoice
import app.bitrig.swirl.engine.RouteRules
import app.bitrig.swirl.engine.RouteState
import app.bitrig.swirl.store.EngineSettings
import app.bitrig.swirl.system.Folders
import app.bitrig.swirl.system.RouteNetwork
import app.bitrig.swirl.ui.AppModel
import app.bitrig.swirl.ui.add.Note
import app.bitrig.swirl.ui.parts.ActionIcon
import app.bitrig.swirl.ui.parts.AlertDialog
import app.bitrig.swirl.ui.parts.ChoiceRow
import app.bitrig.swirl.ui.parts.Group
import app.bitrig.swirl.ui.parts.InfoRow
import app.bitrig.swirl.ui.parts.LinkRow
import app.bitrig.swirl.ui.parts.LoadingIndicator
import app.bitrig.swirl.ui.parts.OutlinedSecureTextField
import app.bitrig.swirl.ui.parts.OutlinedTextField
import app.bitrig.swirl.ui.parts.Row
import app.bitrig.swirl.ui.parts.SegmentedControl
import app.bitrig.swirl.ui.parts.SwitchRow
import app.bitrig.swirl.ui.parts.TextButton
import app.bitrig.swirl.ui.parts.TextDialog
import app.bitrig.swirl.ui.parts.readable
import app.bitrig.swirl.ui.theme.LocalStatusColors
import java.util.UUID

/** The route on the Privacy page: the way for everything and for each kind, the VPN, the proxy, exceptions, less to recognize, what waits now, and the Test. */
fun LazyListScope.routeSettings(app: AppModel) {
  item { RouteSections(app) }
}

@Composable
private fun RouteSections(app: AppModel) {
  val settings by app.settings.state.collectAsStateWithLifecycle()
  val known by RouteNetwork.state.collectAsStateWithLifecycle()
  val server by app.swirl.remote.serverRoute.collectAsStateWithLifecycle()
  val shown by app.transfers.state.collectAsStateWithLifecycle()
  // While a server is shown, its own route. This phone's stays in its settings, since its own connections follow it, the one to the
  // server too, and is changed while This Device is shown.
  val isServer = isServerShown(app)
  val own = if (isServer) shown.statistics else ownStatistics(app)
  val state = (if (isServer) server?.state else known) ?: RouteState()
  val rules = if (isServer) server?.rules ?: RouteRules() else settings.route
  val mayChange = mayChangeSettings(app)
  val status = LocalStatusColors.current
  val context = LocalContext.current
  var showsKinds by rememberSaveable { mutableStateOf(false) }
  var editsProxy by rememberSaveable { mutableStateOf(false) }
  var addsException by rememberSaveable { mutableStateOf(false) }
  fun set(new: RouteRules) {
    if (isServer) app.swirl.stores.perform { app.swirl.remote.setServerRoute(new) }
    else app.settings.set("route" to EngineClient.json.encodeToJsonElement(RouteRules.serializer(), new))
  }
  fun ask(method: String, vararg arguments: Pair<String, Any?>) = app.swirl.stores.perform { call(method, *arguments) }

  ServerSettings(app) { Column(Modifier.fillMaxWidth(), Arrangement.spacedBy(16.dp), Alignment.CenterHorizontally) {
    if (isServer) Note(stringResource(R.string.remote_route_own, app.swirl.remote.chosenServer?.name.orEmpty()), Modifier.readable())
    Group(Modifier.readable(), stringResource(R.string.route), stringResource(R.string.route_note)) {
      row { SwitchRow(stringResource(R.string.only_vpn), rules.isOnlyVpn, icon = R.drawable.ic_shield) { set(rules.withOnlyVpn(it)) } }
      row {
        ChoiceRow(stringResource(R.string.everything_goes), RouteChoice.ways, rules.everything.type, { wayName(it) }) { way ->
          when (way) {
            RouteChoice.INTERFACE -> (state.interfaces.firstOrNull { !it.isVPN } ?: state.interfaces.firstOrNull())?.let { ask("route.useInterface", "name" to it.name) }
            RouteChoice.PROXY -> {
              set(rules.copy(everything = RouteChoice(way)))
              if (rules.proxy == null) editsProxy = true
            }
            else -> set(rules.copy(everything = RouteChoice(way)))
          }
        }
      }
      rules.everything.network?.takeIf { rules.everything.type == RouteChoice.INTERFACE }?.let { picked ->
        row {
          val names = (state.interfaces.map { it.name } + picked.name).distinct()
          ChoiceRow(stringResource(R.string.network_section), names, picked.name, { name ->
            state.interfaces.firstOrNull { it.name == name }?.title ?: stringResource(R.string.not_connected_named, name)
          }) { ask("route.useInterface", "name" to it) }
        }
      }
      if (state.outsideVPN.isNotEmpty()) {
        row { Row(stringResource(R.string.outside_vpn, state.outsideVPN.joinToString(", ")), icon = R.drawable.ic_warning, iconColor = status.warning) }
      }
      row {
        Row(stringResource(R.string.each_kind), Modifier.clickable(role = Role.Button) { showsKinds = !showsKinds }) {
          Icon(painterResource(if (showsKinds) R.drawable.ic_expand_less else R.drawable.ic_expand_more), null, tint = MaterialTheme.colorScheme.outline)
        }
      }
    }
    if (showsKinds) {
      state.groups.forEach { group ->
        Group(Modifier.readable(), group.name) {
          group.kinds.forEach { kind ->
            row {
              val choices = listOf<String?>(null, RouteChoice.DIRECT, RouteChoice.VPN, RouteChoice.PROXY, RouteChoice.OFF)
              ChoiceRow(kind.name, choices, rules.kinds[kind.id]?.type, { type -> type?.let { wayName(it) } ?: stringResource(R.string.like_everything) }) { type ->
                set(rules.copy(kinds = if (type == null) rules.kinds - kind.id else rules.kinds + (kind.id to RouteChoice(type))))
              }
            }
          }
        }
      }
      Text(stringResource(R.string.kinds_note), Modifier.readable(), color = MaterialTheme.colorScheme.onSurfaceVariant, style = MaterialTheme.typography.bodySmall)
    }

    // What goes which way now, and the Test, which only runs when asked because it asks servers outside Swirl.
    Group(Modifier.readable(), stringResource(R.string.route_now), stringResource(R.string.test_note)) {
      state.emergency?.let { why -> row { Row(why + " " + stringResource(R.string.route_goes_on), icon = R.drawable.ic_warning, iconColor = status.error) } }
      state.lines.forEach { line ->
        row { Row(line.name, detail = line.summary, detailColor = if (line.isWaiting) status.warning else MaterialTheme.colorScheme.onSurfaceVariant) }
      }
      val shownLines = state.lines.map { it.summary }.toSet()
      // What the transfers of the device that's shown can't do because of its route.
      own.route.problems.map { it.message }.distinct().filter { it !in shownLines }.forEach { message ->
        row { Row(message, icon = R.drawable.ic_info) }
      }
      row {
        Row(stringResource(R.string.test_way), isEnabled = mayChange) {
          if (state.isTesting) LoadingIndicator() else ActionIcon(R.drawable.ic_refresh, stringResource(R.string.test_way), isEnabled = mayChange) { ask("route.test") }
        }
      }
      state.report?.let { report ->
        report.problem?.let { row { Row(it, icon = R.drawable.ic_warning, iconColor = status.warning) } }
        report.delay?.let { row { InfoRow(stringResource(R.string.delay), "$it ms") } }
        report.address?.let { row { InfoRow(stringResource(R.string.address_seen), it) } }
        row { Row(stringResource(R.string.udp), detail = report.udp, detailColor = if (report.udpWorks) status.upload else status.warning) }
      }
    }

    // Android says which network is the VPN. Its own lock protects even better, and only the person can turn it on. A server says it itself.
    Group(Modifier.readable(), stringResource(R.string.vpn), if (isServer) null else stringResource(R.string.vpn_android_note) + "\n\n" + stringResource(R.string.always_on_note)) {
      if (rules.usesVpn) {
        row {
          val vpn = state.vpn
          Row(
            stringResource(R.string.vpn), detail = vpn?.title ?: state.vpnProblem, icon = if (vpn != null) R.drawable.ic_check_circle else R.drawable.ic_warning,
            iconColor = if (vpn != null) status.upload else status.warning)
        }
        if (state.candidates.size > 1 || rules.vpn != null) {
          row {
            val names = listOf<String?>(null) + (state.candidates.map { it.name } + listOfNotNull(rules.vpn?.name)).distinct()
            ChoiceRow(stringResource(R.string.which_vpn), names, rules.vpn?.name, { name ->
              name?.let { state.candidates.firstOrNull { it.name == name }?.title ?: stringResource(R.string.not_connected_named, name) } ?: stringResource(R.string.find_automatically)
            }) { ask("route.pickVPN", "name" to it) }
          }
        }
      }
      if (!isServer) row { LinkRow(stringResource(R.string.open_vpn_settings), icon = R.drawable.ic_shield, isOutside = true) { Folders.start(context, Intent(Settings.ACTION_VPN_SETTINGS)) } }
    }

    if (rules.usesProxy || rules.proxy != null) {
      Group(Modifier.readable(), stringResource(R.string.proxy), stringResource(R.string.proxy_note)) {
        val proxy = rules.proxy
        if (proxy == null) {
          row { LinkRow(stringResource(R.string.set_up_proxy), isEnabled = mayChange) { editsProxy = true } }
        } else {
          row { LinkRow("${ProxyServer.kindName(proxy.kind)} ${authority(proxy)}", icon = R.drawable.ic_edit, isEnabled = mayChange) { editsProxy = true } }
          if (proxy.username.isNotEmpty()) {
            row { InfoRow(stringResource(R.string.sign_in), stringResource(if (state.hasPassword) R.string.password_saved else R.string.no_password, proxy.username)) }
          }
          if (state.passwordProblem) row { Row(stringResource(R.string.password_unreadable), icon = R.drawable.ic_warning, iconColor = status.warning) }
          state.proxyProblems.forEach { problem -> row { Row(problem, icon = R.drawable.ic_warning, iconColor = status.warning) } }
          row {
            val reach = if (proxy.network.type == RouteChoice.VPN) RouteChoice.VPN else "automatic"
            ChoiceRow(stringResource(R.string.reach_proxy), listOf("automatic", RouteChoice.VPN), reach, {
              stringResource(if (it == RouteChoice.VPN) R.string.only_vpn else R.string.automatically)
            }) { set(rules.copy(proxy = proxy.copy(network = NetworkChoice(it)))) }
          }
        }
      }
    }

    Group(Modifier.readable(), stringResource(R.string.exceptions), stringResource(R.string.exceptions_note)) {
      row { SwitchRow(stringResource(R.string.local_devices), rules.allowsLocalNetwork) { set(rules.withLocalNetwork(it)) } }
      rules.exceptions.filter { it.type != "localNetwork" }.forEach { exception ->
        row {
          Row(exception.text) {
            ActionIcon(R.drawable.ic_remove, stringResource(R.string.remove), isEnabled = mayChange) { set(rules.copy(exceptions = rules.exceptions - exception)) }
          }
        }
      }
      row { LinkRow(stringResource(R.string.add_exception), icon = R.drawable.ic_add, isEnabled = mayChange) { addsException = true } }
    }

    Group(Modifier.readable(), footer = stringResource(R.string.less_to_recognize_note)) {
      row { SwitchRow(stringResource(R.string.less_to_recognize), settings.lessToRecognize, icon = R.drawable.ic_lock) { app.settings.set(EngineSettings::lessToRecognize, it) } }
    }
  } }

  if (editsProxy) ProxyDialog(rules.proxy, state.hasPassword, { editsProxy = false }) { proxy, password ->
    editsProxy = false
    ask("route.setProxy", "proxy" to proxy?.let { EngineClient.json.encodeToJsonElement(ProxyServer.serializer(), it) }, "password" to password)
  }
  if (addsException) {
    TextDialog(
      stringResource(R.string.add_exception), "", stringResource(R.string.exceptions), stringResource(R.string.add), { addsException = false },
      hint = "nas.local, 192.168.1.0/24",
    ) {
      addsException = false
      ask("route.addException", "text" to it)
    }
  }
}

@Composable
private fun wayName(type: String) = stringResource(
  when (type) {
    RouteChoice.VPN -> R.string.only_vpn
    RouteChoice.INTERFACE -> R.string.route_interface
    RouteChoice.PROXY -> R.string.route_proxy
    RouteChoice.OFF -> R.string.off
    else -> R.string.route_direct
  })

private fun authority(proxy: ProxyServer) = if (':' in proxy.host) "[${proxy.host}]:${proxy.port}" else "${proxy.host}:${proxy.port}"

/**
 * The proxy's details. The password goes straight to the engine's encrypted store and is never shown again: an empty field keeps the
 * saved one. Another server gets another ID, so that the password of the one before is never sent to it.
 */
@Composable
private fun ProxyDialog(existing: ProxyServer?, hasPassword: Boolean, dismiss: () -> Unit, done: (ProxyServer?, String?) -> Unit) {
  var kind by rememberSaveable { mutableStateOf(existing?.kind?.takeIf { it in ProxyServer.kinds } ?: "socks5") }
  var host by rememberSaveable { mutableStateOf(existing?.host.orEmpty()) }
  var port by rememberSaveable { mutableStateOf(existing?.port?.toString().orEmpty()) }
  var username by rememberSaveable { mutableStateOf(existing?.username.orEmpty()) }
  // Not kept when Android closes the app, which would write the password down.
  val password = remember { TextFieldState() }
  val newId = rememberSaveable { UUID.randomUUID().toString() }
  val address = host.trim()
  val number = if (port.isBlank()) ProxyServer.usualPort(kind) else port.trim().toIntOrNull() ?: 0
  val isValid = address.isNotEmpty() && address.length <= 253 && number in 1..65535 && username.length <= 255 && (kind == "socks5" || ':' !in username)
  AlertDialog(
    dismiss,
    {
      TextButton({
        val id = existing?.takeIf { it.host == address && it.kind == kind }?.id ?: newId
        val name = username.trim()
        val typed = password.text.toString()
        done(ProxyServer(id, kind, address, number, name, existing?.network ?: NetworkChoice()), if (name.isEmpty()) "" else typed.ifEmpty { null })
      }, enabled = isValid) { Text(stringResource(R.string.save)) }
    },
    dismissButton = { TextButton(dismiss) { Text(stringResource(R.string.cancel)) } },
    title = { Text(stringResource(R.string.proxy)) },
    text = {
      Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
        Text(stringResource(R.string.proxy_kind), color = MaterialTheme.colorScheme.onSurfaceVariant, style = MaterialTheme.typography.labelMedium)
        SegmentedControl(ProxyServer.kinds, kind, { ProxyServer.kindName(it) }, Modifier.fillMaxWidth()) { kind = it }
        OutlinedTextField(host, { host = it }, Modifier.fillMaxWidth(), label = { Text(stringResource(R.string.address)) }, placeholder = { Text("proxy.example.com") },
          keyboardOptions = KeyboardOptions(autoCorrectEnabled = false, keyboardType = KeyboardType.Uri), singleLine = true)
        OutlinedTextField(port, { value -> port = value.filter { it.isDigit() }.take(5) }, Modifier.fillMaxWidth(), label = { Text(stringResource(R.string.port)) },
          placeholder = { Text(ProxyServer.usualPort(kind).toString()) }, keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Number), singleLine = true)
        OutlinedTextField(username, { username = it }, Modifier.fillMaxWidth(), label = { Text(stringResource(R.string.name)) }, placeholder = { Text(stringResource(R.string.optional)) },
          keyboardOptions = KeyboardOptions(autoCorrectEnabled = false), singleLine = true)
        OutlinedSecureTextField(
          password, Modifier.fillMaxWidth().semantics { contentType = ContentType.Password }, label = { Text(stringResource(R.string.field_password)) },
          placeholder = { Text(stringResource(if (hasPassword && existing != null && existing.kind == kind && existing.host == address) R.string.saved_secret else R.string.optional)) },
          keyboardOptions = KeyboardOptions(autoCorrectEnabled = false, keyboardType = KeyboardType.Password))
        Text(stringResource(R.string.password_note), color = MaterialTheme.colorScheme.onSurfaceVariant, style = MaterialTheme.typography.bodySmall)
        if (existing != null) TextButton({ done(null, null) }) { Text(stringResource(R.string.remove_proxy), color = LocalStatusColors.current.error) }
      }
    },
  )
}
