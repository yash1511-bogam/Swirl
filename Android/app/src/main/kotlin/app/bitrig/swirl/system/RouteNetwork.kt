package app.bitrig.swirl.system

import android.content.Context
import android.net.ConnectivityManager
import android.net.LinkProperties
import android.net.Network
import android.net.NetworkCapabilities
import android.net.NetworkRequest
import app.bitrig.swirl.engine.EngineClient
import app.bitrig.swirl.engine.RelayAccess
import app.bitrig.swirl.engine.RouteChoice
import app.bitrig.swirl.engine.RouteRules
import app.bitrig.swirl.engine.RouteState
import app.bitrig.swirl.engine.TrafficKind
import app.bitrig.swirl.service.RouteNotice
import app.bitrig.swirl.store.Swirl
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.flow.map
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch
import kotlinx.coroutines.withTimeoutOrNull
import kotlinx.serialization.json.JsonObject
import java.net.InetSocketAddress
import java.net.Proxy
import java.util.Base64
import java.util.concurrent.ConcurrentHashMap

/**
 * Which way the app's own connections go. The engine decides for every kind of traffic, as it does for its own; this says
 * what it decided, for what Kotlin loads itself: app updates, preview pictures, links looked at before adding, players.
 *
 * For a kind such as [TrafficKind.AppUpdates]:
 * - `RouteNetwork.ready(context, kind)` waits until the kind may go (starting the engine if it has to) and returns its [Way], or
 *   null when it's off or doesn't get there in time. `way(context, kind)` answers at once.
 * - [Way.Direct]: connect as usual.
 * - [Way.Bound]: only on [Way.Bound.network]: `network.openConnection(url)`, `network.socketFactory` or `network.bindSocket(socket)`.
 *   Names are looked up on that network too, never on another one.
 * - [Way.Proxied]: through Swirl's relay on this device, which goes the way the route says and looks names up there:
 *   `url.openConnection(way.proxy)`, with the relay's name and password given to Java's `Authenticator` for that connection only, so
 *   that HTTPS carries them in its tunnel's CONNECT and nowhere inside it, or [Way.Proxied.proxyUrl] for what takes a proxy as an
 *   address. Never look a name up yourself then.
 * - [Way.Waiting] and [Way.Off]: don't connect. `message` says why, in the person's language, when the engine said.
 * - What stays connected watches [changes] and closes once its way isn't the way anymore, as the engine's own connections do.
 *
 * `RoutedHttp` (system/RoutedHttp.kt) does all of this, and Kotlin's web connections are only made there.
 *
 * Until the engine has said anything, only a kind whose own choice is direct may go: closed by default. It also watches every
 * network, VPNs too, and tells the engine (`route.networks`), whose sockets are bound by the handles Android gives.
 */
object RouteNetwork {
  /** What the engine decided for a kind, before it's made into something to connect with. */
  sealed interface Decision {
    data object Direct : Decision
    data class Bound(val handle: Long, val name: String?) : Decision
    data object Proxied : Decision
    data class Waiting(val message: String?) : Decision
    data class Off(val message: String?) : Decision
  }

  /** What a kind of traffic may do now. */
  sealed interface Way {
    data object Direct : Way

    /** Only on this network, names too. */
    data class Bound(val network: Network) : Way

    /** Through Swirl's relay on this device. Its password is made at each start of the relay and never leaves the app. */
    class Proxied(val access: RelayAccess) : Way {
      /** The relay, as Java's connections take it. Reaching it never leaves this device, and the address needs no lookup. */
      val proxy: Proxy get() = Proxy(Proxy.Type.HTTP, InetSocketAddress("127.0.0.1", access.port))

      /** The value of the `Proxy-Authorization` header. */
      val authorization: String get() = "Basic " + Base64.getEncoder().encodeToString("${access.username}:${access.password}".toByteArray())

      /** `http://name:password@127.0.0.1:port`. */
      val proxyUrl: String get() = "http://${access.username}:${access.password}@127.0.0.1:${access.port}"

      override fun toString() = "proxied by $access"
    }

    data class Waiting(val message: String?) : Way

    data class Off(val message: String?) : Way

    val mayGo: Boolean get() = this is Direct || this is Bound || this is Proxied
  }

  private data class Seen(val network: Network, val capabilities: NetworkCapabilities?, val properties: LinkProperties?)

  private val latest = MutableStateFlow<RouteState?>(null)

  /** What the engine said last, for the privacy page. Null until it has said anything. */
  val state: StateFlow<RouteState?> = latest

  /** Null until Android has said anything, so that the engine isn't told "no networks" before it knows. */
  private val networks = MutableStateFlow<Map<Long, Seen>?>(null)
  private val relays = ConcurrentHashMap<TrafficKind, RelayAccess>()

  @Volatile
  private var swirl: Swirl? = null

  /** Watches every network, VPNs too, and tells the engine whenever it runs. Once; calling it again does nothing. */
  fun attach(context: Context, swirl: Swirl) {
    synchronized(this) {
      if (this.swirl != null) return
      this.swirl = swirl
    }
    val manager = context.applicationContext.getSystemService(ConnectivityManager::class.java)
    // Android leaves VPNs out of what an app hears about unless it asks for them.
    manager.registerNetworkCallback(NetworkRequest.Builder().removeCapability(NetworkCapabilities.NET_CAPABILITY_NOT_VPN).build(), Watcher)
    swirl.scope.launch {
      combine(networks, swirl.isRunning) { seen, isRunning -> if (isRunning && seen != null) report(seen, manager.activeNetwork) else null }
        .distinctUntilChanged()
        .collect { list -> if (list != null) swirl.stores.perform { call("route.networks", "networks" to list) } }
    }
    // A stopped engine's relay may be gone with it.
    swirl.scope.launch { swirl.isRunning.collect { if (!it) relays.clear() } }
  }

  /** From the engine's `route` event. A way that was in use went away: everything waits, and the person hears so once. */
  fun apply(context: Context, new: RouteState) {
    val old = latest.value
    latest.value = new
    val emergency = new.emergency
    if (emergency != null && old?.emergency == null) {
      if (swirl?.settings?.values?.notifyOnErrors != false) RouteNotice.post(context, emergency)
    } else if (emergency == null && old?.emergency != null) {
      RouteNotice.cancel(context)
    }
  }

  /** What a kind may do now. It only suspends to start the relay the first time a kind goes through the proxy. */
  suspend fun way(context: Context, kind: TrafficKind): Way {
    val swirl = Swirl.get(context)
    attach(context, swirl)
    // What an engine that doesn't run said may be old: the VPN may have gone since.
    val state = latest.value.takeIf { swirl.isRunning.value }
    return when (val decision = decide(state, swirl.settings.values.route, kind)) {
      Decision.Direct -> Way.Direct
      is Decision.Bound -> networks.value?.get(decision.handle)?.network?.let { Way.Bound(it) } ?: Way.Waiting(null)
      Decision.Proxied -> relay(swirl, kind)?.let { Way.Proxied(it) } ?: Way.Waiting(null)
      is Decision.Waiting -> Way.Waiting(decision.message)
      is Decision.Off -> Way.Off(decision.message)
    }
  }

  /** Waits until the kind may go, at most `timeoutMillis`, keeping the engine running meanwhile. Null when it's off or doesn't in time. */
  suspend fun ready(context: Context, kind: TrafficKind, timeoutMillis: Long = 30_000): Way? {
    val swirl = Swirl.get(context)
    attach(context, swirl)
    return swirl.withEngine("route") {
      withTimeoutOrNull(timeoutMillis) {
        var way = way(context, kind)
        while (way is Way.Waiting) {
          val seen = latest.value
          latest.first { it !== seen }
          way = way(context, kind)
        }
        way.takeIf { it.mayGo }
      }
    }
  }

  /** The decision for one kind whenever the engine changes it. */
  fun changes(kind: TrafficKind): Flow<Decision> = latest.map { decide(it, swirl?.settings?.values?.route ?: RouteRules(), kind) }.distinctUntilChanged()

  /** After the relay didn't answer: the next way through it asks the engine again, which starts it if it has to. */
  fun forgetRelay() = relays.clear()

  /** What the engine said about a kind, or without that, what the settings allow before it has: only a choice that's direct. */
  internal fun decide(state: RouteState?, rules: RouteRules, kind: TrafficKind): Decision {
    val way = state?.ways?.get(kind.id) ?: return when (rules.choice(kind).type) {
      RouteChoice.DIRECT -> Decision.Direct
      RouteChoice.OFF -> Decision.Off(null)
      else -> Decision.Waiting(null)
    }
    return when (way.way) {
      "direct" -> Decision.Direct
      "interface" -> way.network?.let { Decision.Bound(it, way.interfaceName) } ?: Decision.Waiting(way.message)
      "proxy" -> Decision.Proxied
      "off" -> Decision.Off(way.message)
      else -> Decision.Waiting(way.message)
    }
  }

  private suspend fun relay(swirl: Swirl, kind: TrafficKind): RelayAccess? {
    relays[kind]?.let { return it }
    return try {
      swirl.call(RelayAccess.serializer(), "route.relay", "kind" to kind.id).also { relays[kind] = it }
    } catch (e: CancellationException) {
      throw e
    } catch (e: Exception) {
      trace { "No relay: ${e::class.simpleName}" }
      null
    }
  }

  /** The networks as the engine reads them (NetworkRoute's `DeviceInterface`), in a steady order. */
  private fun report(seen: Map<Long, Seen>, active: Network?): List<JsonObject> = seen.values.mapNotNull { (network, capabilities, properties) ->
    val name = properties?.interfaceName ?: return@mapNotNull null
    val known = capabilities ?: return@mapNotNull null
    EngineClient.json(
      "name" to name, "medium" to medium(known), "isVPN" to known.hasTransport(NetworkCapabilities.TRANSPORT_VPN), "isUp" to true,
      // Link-local addresses carry their interface after a %, which says nothing the name doesn't.
      "addresses" to properties.linkAddresses.mapNotNull { it.address.hostAddress?.substringBefore('%') }.take(16),
      "isDefault" to (network == active), "networkHandle" to network.networkHandle,
    )
  }.sortedBy { it.toString() }

  /** A VPN's network also names the one it runs over, so the VPN comes first. */
  private fun medium(capabilities: NetworkCapabilities) = when {
    capabilities.hasTransport(NetworkCapabilities.TRANSPORT_VPN) -> "tunnel"
    capabilities.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) -> "wifi"
    capabilities.hasTransport(NetworkCapabilities.TRANSPORT_CELLULAR) -> "cellular"
    capabilities.hasTransport(NetworkCapabilities.TRANSPORT_ETHERNET) -> "wired"
    else -> "other"
  }

  private object Watcher : ConnectivityManager.NetworkCallback() {
    private fun change(network: Network, edit: (Seen) -> Seen) = networks.update { all ->
      val known = all.orEmpty()
      known + (network.networkHandle to edit(known[network.networkHandle] ?: Seen(network, null, null)))
    }

    override fun onAvailable(network: Network) = change(network) { it }

    override fun onCapabilitiesChanged(network: Network, networkCapabilities: NetworkCapabilities) = change(network) { it.copy(capabilities = networkCapabilities) }

    override fun onLinkPropertiesChanged(network: Network, linkProperties: LinkProperties) = change(network) { it.copy(properties = linkProperties) }

    override fun onLost(network: Network) = networks.update { it.orEmpty() - network.networkHandle }
  }
}
