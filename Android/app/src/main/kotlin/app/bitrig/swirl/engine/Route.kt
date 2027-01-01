package app.bitrig.swirl.engine

import kotlinx.serialization.SerialName
import kotlinx.serialization.Serializable
import java.util.UUID

/** Everything Swirl connects for, by the names the engine keeps in settings (NetworkRoute's `TrafficKind`). */
enum class TrafficKind(val id: String) {
  OutgoingPeers("outgoingPeers"), IncomingPeers("incomingPeers"), Dht("dht"), LocalDiscovery("localDiscovery"), Trackers("trackers"), Web("web"),
  Cloud("cloud"), Sftp("sftp"), Ftp("ftp"), Smb("smb"), MediaTools("mediaTools"), MediaUpdates("mediaUpdates"), Playback("playback"), Thumbnails("thumbnails"),
  AppUpdates("appUpdates"), LinkPreviews("linkPreviews"), PortMapping("portMapping"), WebSeeds("webSeeds"), WebDownloads("webDownloads"),
  RemoteControl("remoteControl"),
}

/** An interface the person picked, remembered by more than its name, as the engine wrote it. */
@Serializable
data class InterfaceIdentity(val name: String, val medium: String = "other", val isVPN: Boolean = false, val networks: List<String> = emptyList())

/** Which way one kind of traffic may go: "direct", "vpn", "interface" (with the interface), "proxy" or "off". */
@Serializable
data class RouteChoice(val type: String = DIRECT, @SerialName("interface") val network: InterfaceIdentity? = null) {
  companion object {
    const val DIRECT = "direct"
    const val VPN = "vpn"
    const val INTERFACE = "interface"
    const val PROXY = "proxy"
    const val OFF = "off"
    /** In the order the settings offer them. */
    val ways = listOf(DIRECT, VPN, INTERFACE, PROXY, OFF)
  }
}

/** How Swirl reaches the proxy: "automatic", "vpn", or "interface" with the interface. */
@Serializable
data class NetworkChoice(val type: String = "automatic", @SerialName("interface") val network: InterfaceIdentity? = null)

/** A proxy, without its password: that's only ever in the engine's encrypted store, and goes there with `route.setProxy`. */
@Serializable
data class ProxyServer(
  val id: String = UUID.randomUUID().toString(),
  /** "socks5", "http" or "https". */
  val kind: String = "socks5",
  val host: String = "",
  val port: Int = 1080,
  /** Empty when it needs no sign-in. */
  val username: String = "",
  val network: NetworkChoice = NetworkChoice(),
) {
  companion object {
    val kinds = listOf("socks5", "http", "https")
    fun usualPort(kind: String) = when (kind) {
      "http" -> 8080
      "https" -> 443
      else -> 1080
    }
    fun kindName(kind: String) = when (kind) {
      "http" -> "HTTP"
      "https" -> "HTTPS"
      else -> "SOCKS5"
    }
  }
}

/** A destination that always goes direct: "host", "domain", "network" with its `value`, or "localNetwork". */
@Serializable
data class RouteException(val type: String, val value: String? = null) {
  val text get() = if (type == "domain") "*.$value" else value.orEmpty()

  companion object {
    val localNetwork = RouteException("localNetwork")
  }
}

/** What the person chose (NetworkRoute's `RouteRules`), as the engine keeps it in the settings under "route". */
@Serializable
data class RouteRules(
  val everything: RouteChoice = RouteChoice(),
  /** Kinds that go another way than `everything`, by their names. */
  val kinds: Map<String, RouteChoice> = emptyMap(),
  val proxy: ProxyServer? = null,
  /** Which interface is the VPN, when the person had to say so. */
  val vpn: InterfaceIdentity? = null,
  val exceptions: List<RouteException> = emptyList(),
) {
  fun choice(kind: TrafficKind) = kinds[kind.id] ?: everything

  /** Everything goes direct, as before there were rules. Only then may Kotlin connect before the engine has said anything. */
  val isDirect get() = everything.type == RouteChoice.DIRECT && kinds.values.all { it.type == RouteChoice.DIRECT }

  /** "Only through the VPN", the simple switch: everything only through the VPN, or the proxy only reached through it. The same as on the Mac. */
  val isOnlyVpn get() = when (everything.type) {
    RouteChoice.VPN -> true
    RouteChoice.PROXY -> proxy?.network?.type == RouteChoice.VPN
    else -> false
  }

  fun withOnlyVpn(on: Boolean): RouteRules = when {
    everything.type == RouteChoice.PROXY && proxy != null ->
      if (on) copy(proxy = proxy.copy(network = NetworkChoice(RouteChoice.VPN)))
      else if (proxy.network.type == RouteChoice.VPN) copy(proxy = proxy.copy(network = NetworkChoice()))
      else this
    on -> copy(everything = RouteChoice(RouteChoice.VPN))
    everything.type == RouteChoice.VPN -> copy(everything = RouteChoice())
    else -> this
  }

  val usesProxy get() = everything.type == RouteChoice.PROXY || kinds.values.any { it.type == RouteChoice.PROXY }

  val usesVpn get() = isOnlyVpn || everything.type == RouteChoice.VPN || kinds.values.any { it.type == RouteChoice.VPN } || vpn != null

  /** Devices on the local network, such as a NAS at home, may always be reached directly. */
  val allowsLocalNetwork get() = exceptions.any { it.type == "localNetwork" }

  fun withLocalNetwork(on: Boolean) = copy(exceptions = (if (on) listOf(RouteException.localNetwork) else emptyList()) + exceptions.filter { it.type != "localNetwork" })

  /** One kind's own way, or null for "like everything". */
  fun with(kind: TrafficKind, choice: RouteChoice?) = copy(kinds = if (choice == null) kinds - kind.id else kinds + (kind.id to choice))
}

/** The `route` event: what each kind of traffic may do now, in the person's language. See Engine+Route.swift. */
@Serializable
data class RouteState(
  val lines: List<RouteLine> = emptyList(),
  /** The way of each kind, by its name. */
  val ways: Map<String, RouteWay> = emptyMap(),
  val groups: List<TrafficGroup> = emptyList(),
  /** The networks that can carry traffic now, for "only through one network". */
  val interfaces: List<RouteInterface> = emptyList(),
  /** What could be the VPN, when it isn't clear. */
  val candidates: List<RouteInterface> = emptyList(),
  val vpn: RouteInterface? = null,
  val vpnProblem: String? = null,
  /** The first reason something waits. */
  val waiting: String? = null,
  /** Why everything waits, while it does because a way that was in use went away, such as the VPN. It goes on by itself once that's back. */
  val emergency: String? = null,
  val hasPassword: Boolean = false,
  val passwordProblem: Boolean = false,
  /** The same two under names that remote control passes on, since a server takes out every member that's named like a password. */
  val savedLogin: Boolean = false,
  val loginUnreadable: Boolean = false,
  val isTesting: Boolean = false,
  val proxyProblems: List<String> = emptyList(),
  /** Kinds that go outside the VPN although the simple switch says only the VPN. */
  val outsideVPN: List<String> = emptyList(),
  val report: RouteReport? = null,
)

@Serializable
data class RouteLine(val group: String, val name: String = "", val summary: String = "", val isWaiting: Boolean = false, val isOff: Boolean = false)

/** "direct", "interface" (bound to `network`), "proxy" (through the proxy, reached on `network` if one is named), "off" or "waiting". */
@Serializable
data class RouteWay(val way: String = "waiting", @SerialName("interface") val interfaceName: String? = null, val network: Long? = null, val message: String? = null)

@Serializable
data class TrafficGroup(val id: String, val name: String = "", val kinds: List<TrafficName> = emptyList())

@Serializable
data class TrafficName(val id: String, val name: String = "")

@Serializable
data class RouteInterface(val name: String, val title: String = name, val isVPN: Boolean = false, val network: Long? = null)

/** The Test's result: the delay in milliseconds, the address others see, and whether UDP goes through. */
@Serializable
data class RouteReport(val kind: String? = null, val delay: Int? = null, val address: String? = null, val udp: String = "", val udpWorks: Boolean = false, val problem: String? = null)

/** How to come through Swirl's relay on this device for one kind of traffic. The password is made at each start of the relay. */
@Serializable
data class RelayAccess(val port: Int, val username: String, val password: String) {
  override fun toString() = "relay $username@127.0.0.1:$port"
}

/** What the route means for the transfers now, as `statistics.route` of every update. */
@Serializable
data class SessionRoute(val acceptsIncoming: Boolean = true, val problems: List<RouteProblem> = emptyList())

/** What the transfers would use and can't now, such as the DHT without UDP through the proxy. */
@Serializable
data class RouteProblem(val kind: String = "", val transport: String = "tcp", val message: String = "", val isWaiting: Boolean = false)
