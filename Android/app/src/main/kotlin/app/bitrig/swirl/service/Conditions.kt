package app.bitrig.swirl.service

import android.Manifest
import android.app.Application
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.PackageManager
import android.content.res.Resources
import android.net.ConnectivityManager
import android.net.LinkProperties
import android.net.Network
import android.net.NetworkCapabilities
import android.net.wifi.WifiInfo
import android.net.wifi.WifiManager
import android.os.Build
import android.os.PowerManager
import androidx.annotation.RequiresApi
import androidx.core.content.ContextCompat
import app.bitrig.swirl.R
import app.bitrig.swirl.engine.WaitReason
import app.bitrig.swirl.store.Swirl
import app.bitrig.swirl.system.attempt
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.flow.SharingStarted
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.map
import kotlinx.coroutines.flow.stateIn
import kotlinx.coroutines.launch

/** Why everything waits: what the engine says holds back every transfer, or, without a `reason`, that there's no network at all. */
data class Waiting(val reason: WaitReason?) {
  fun message(resources: Resources): String = reason?.message ?: resources.getString(R.string.no_connection)
}

/**
 * Measures what the engine's conditions ask about and tells it, and the engine decides for every transfer: the network in use and its
 * name, roaming, the battery, the heat, and whether the screen is on. The network goes to the engine as before (`app.network`), so that it
 * notices another one, also of the same kind, such as a VPN that went on. Media downloads wait with the transfers, in the engine's model.
 */
class Conditions(private val context: Application, private val swirl: Swirl) {
  private data class Connection(
    val isThere: Boolean, val isMetered: Boolean, val link: Link? = null, val isRoaming: Boolean = false, val wifiName: String? = null,
  )

  /**
   * The network apps use now. By it the engine notices another one, also of the same kind, such as a VPN that went on. Its `addresses`
   * are this phone's own there, which a server that it sends a transfer to may connect to ("Send To").
   */
  private data class Link(
    val handle: Long, val kind: String, val isVpn: Boolean, val name: String?, val gateways: List<String>, val addresses: List<String> = emptyList(),
  )

  private data class Screen(val isOn: Boolean, val offSince: Double?)

  /** What the engine is told about the device besides the network, in the names of `DeviceState`. */
  private data class Device(
    val connection: String, val wifiName: String?, val isRoaming: Boolean?, val isCharging: Boolean?, val batteryLevel: Double?, val heat: String?,
    val isInUse: Boolean, val idleSince: Double?, val isSavingPower: Boolean,
  ) {
    fun arguments() = arrayOf<Pair<String, Any?>>(
      "connection" to connection, "wifiName" to wifiName, "isRoaming" to isRoaming, "isCharging" to isCharging, "batteryLevel" to batteryLevel,
      "heat" to heat, "isInUse" to isInUse, "idleSince" to idleSince, "isSavingPower" to isSavingPower,
    )
  }

  private data class Report(val connection: Connection, val device: Device, val isRunning: Boolean)

  private val connection = MutableStateFlow(Connection(isThere = true, isMetered = false))
  private val heat = MutableStateFlow<String?>(null)
  private val screen = MutableStateFlow(Screen(isOn = true, offSince = null))
  /** Battery saving mode, in which the engine's DHT only asks (BEP 43). */
  private val saving = MutableStateFlow(false)
  private val holding = MutableStateFlow<Waiting?>(null)

  /** Why everything waits now, or null when nothing holds every transfer back. */
  val waiting: StateFlow<Waiting?> = holding

  private var watcher: Watcher? = null

  /** The Wi-Fi's name, while Android tells it, for the page where networks are chosen. */
  val wifiName: StateFlow<String?> = connection.map { it.wifiName }.stateIn(swirl.scope, SharingStarted.Eagerly, null)

  /** Only with this does Android say the Wi-Fi's name, and only to an app that may know the location. */
  private fun watch(manager: ConnectivityManager) {
    watcher = (if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) Watcher(ConnectivityManager.NetworkCallback.FLAG_INCLUDE_LOCATION_INFO) else Watcher()).also(manager::registerDefaultNetworkCallback)
  }

  /** Asks Android about the network again, once Swirl may know the Wi-Fi's name: it only tells that with the next change otherwise. */
  fun lookAgain() {
    val manager = context.getSystemService(ConnectivityManager::class.java)
    watcher?.let { attempt { manager.unregisterNetworkCallback(it) } }
    watch(manager)
  }

  fun start() {
    val manager = context.getSystemService(ConnectivityManager::class.java)
    watch(manager)
    if (manager.activeNetwork == null) connection.value = Connection(isThere = false, isMetered = false)

    val power = context.getSystemService(PowerManager::class.java)
    heat.value = heatName(power.currentThermalStatus)
    power.addThermalStatusListener(ContextCompat.getMainExecutor(context)) { heat.value = heatName(it) }
    screen.value = Screen(power.isInteractive, if (power.isInteractive) null else now())
    val screenChanges = IntentFilter().apply {
      addAction(Intent.ACTION_SCREEN_ON)
      addAction(Intent.ACTION_SCREEN_OFF)
    }
    ContextCompat.registerReceiver(
      context,
      object : BroadcastReceiver() {
        override fun onReceive(context: Context, intent: Intent) {
          screen.value = if (intent.action == Intent.ACTION_SCREEN_OFF) Screen(false, now()) else Screen(true, null)
        }
      }, screenChanges, ContextCompat.RECEIVER_NOT_EXPORTED)
    saving.value = power.isPowerSaveMode
    ContextCompat.registerReceiver(
      context,
      object : BroadcastReceiver() {
        override fun onReceive(context: Context, intent: Intent) { saving.value = power.isPowerSaveMode }
      }, IntentFilter(PowerManager.ACTION_POWER_SAVE_MODE_CHANGED), ContextCompat.RECEIVER_NOT_EXPORTED)

    swirl.scope.launch {
      combine(connection, Power.state(context), heat, screen, combine(swirl.isRunning, saving) { running, saves -> running to saves }) {
        connection, battery, heat, screen, (isRunning, isSaving) ->
        // The Wi-Fi's name goes to the engine only while its conditions ask about it: this phone's own, also while a server is shown.
        val names = swirl.ownSettings().queue.conditions.let { it.onlyNetworks.isNotEmpty() || it.avoidedNetworks.isNotEmpty() }
        val device = Device(
          connection = if (!connection.isThere) "offline" else when (connection.link?.kind) {
            "wifi" -> "wifi"
            "cellular" -> "cellular"
            "ethernet" -> "wired"
            else -> "other"
          },
          wifiName = connection.wifiName.takeIf { names }, isRoaming = connection.isRoaming,
          isCharging = !battery.isOnBattery, batteryLevel = battery.batteryLevel?.let { it / 100.0 }.takeIf { battery.hasBattery },
          heat = heat, isInUse = screen.isOn, idleSince = screen.offSince, isSavingPower = isSaving,
        )
        Report(connection, device, isRunning)
      }.distinctUntilChanged().collect { report ->
        val link = report.connection.link
        if (report.isRunning) swirl.stores.perform {
          call(
            "app.network", "available" to report.connection.isThere, "metered" to report.connection.isMetered, "network" to link?.handle,
            "kind" to link?.kind, "vpn" to link?.isVpn, "interface" to link?.name, "gateways" to link?.gateways, "addresses" to link?.addresses,
          )
          call("conditions.report", *report.device.arguments())
        }
      }
    }
    swirl.scope.launch {
      // The engine says what holds every transfer back. Without any network, nothing has to: everything waits by itself.
      combine(connection, swirl.transfers.state) { connection, transfers ->
        if (!connection.isThere) Waiting(null) else transfers.statistics.waiting?.let(::Waiting)
      }.distinctUntilChanged().collect { holding.value = it }
    }
  }

  private inner class Watcher : ConnectivityManager.NetworkCallback {
    constructor() : super()

    @RequiresApi(Build.VERSION_CODES.S)
    constructor(flags: Int) : super(flags)

    // What Android said about the network in use. Another network starts afresh.
    private var current: Triple<Network, NetworkCapabilities?, LinkProperties?>? = null

    private fun said(network: Network, capabilities: NetworkCapabilities? = null, properties: LinkProperties? = null) {
      val last = current?.takeIf { it.first == network }
      val now = Triple(network, capabilities ?: last?.second, properties ?: last?.third)
      current = now
      val known = now.second ?: return
      connection.value = Connection(
        known.hasCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET), !known.hasCapability(NetworkCapabilities.NET_CAPABILITY_NOT_METERED),
        link(network, known, now.third),
        // Only mobile data roams.
        isRoaming = known.hasTransport(NetworkCapabilities.TRANSPORT_CELLULAR) && !known.hasCapability(NetworkCapabilities.NET_CAPABILITY_NOT_ROAMING),
        wifiName = wifiName(known),
      )
    }

    override fun onCapabilitiesChanged(network: Network, capabilities: NetworkCapabilities) = said(network, capabilities = capabilities)

    override fun onLinkPropertiesChanged(network: Network, linkProperties: LinkProperties) = said(network, properties = linkProperties)

    override fun onLost(network: Network) {
      current = null
      connection.value = Connection(isThere = false, isMetered = false)
    }
  }

  private fun link(network: Network, capabilities: NetworkCapabilities, properties: LinkProperties?) = Link(
    handle = network.networkHandle,
    kind = when {
      capabilities.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) -> "wifi"
      capabilities.hasTransport(NetworkCapabilities.TRANSPORT_CELLULAR) -> "cellular"
      capabilities.hasTransport(NetworkCapabilities.TRANSPORT_ETHERNET) -> "ethernet"
      else -> "other"
    },
    isVpn = capabilities.hasTransport(NetworkCapabilities.TRANSPORT_VPN),
    name = properties?.interfaceName,
    gateways = properties?.routes.orEmpty().filter { it.isDefaultRoute }.mapNotNull { it.gateway?.hostAddress },
    // "192.168.1.20/24" or "fd00::20/64", as LinkAddress writes them.
    addresses = properties?.linkAddresses.orEmpty().take(32).map { it.toString() },
  )

  /** What Android says instead of a name it doesn't tell: `WifiManager.UNKNOWN_SSID`, which has its own constant only from Android 11 on. */
  private val UNKNOWN_NAME = "<unknown ssid>"

  /** The Wi-Fi's name, which Android only tells an app that may know the location. Anyone nearby can choose it, so it's cut short. */
  private fun wifiName(capabilities: NetworkCapabilities): String? {
    if (!capabilities.hasTransport(NetworkCapabilities.TRANSPORT_WIFI)) return null
    if (ContextCompat.checkSelfPermission(context, Manifest.permission.ACCESS_FINE_LOCATION) != PackageManager.PERMISSION_GRANTED) return null
    val info = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) capabilities.transportInfo as? WifiInfo else oldWifiInfo()
    return info?.ssid?.takeIf { it != UNKNOWN_NAME }?.removeSurrounding("\"")?.take(64)?.takeIf { it.isNotBlank() }
  }

  /** Before Android 12, the Wi-Fi's name came from the Wi-Fi manager. */
  @Suppress("DEPRECATION")
  private fun oldWifiInfo(): WifiInfo? = context.getSystemService(WifiManager::class.java)?.connectionInfo

  /** Android's seven steps of heat in the four the engine knows. */
  private fun heatName(status: Int) = when (status) {
    PowerManager.THERMAL_STATUS_NONE -> "nominal"
    PowerManager.THERMAL_STATUS_LIGHT, PowerManager.THERMAL_STATUS_MODERATE -> "fair"
    PowerManager.THERMAL_STATUS_SEVERE -> "serious"
    else -> "critical"
  }

  private fun now() = System.currentTimeMillis() / 1000.0
}
