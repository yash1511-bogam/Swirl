package app.bitrig.swirl.engine.demo

import app.bitrig.swirl.engine.EngineClient
import app.bitrig.swirl.engine.EngineException
import app.bitrig.swirl.engine.InterfaceIdentity
import app.bitrig.swirl.engine.ProxyServer
import app.bitrig.swirl.engine.RouteChoice
import app.bitrig.swirl.engine.RouteException
import app.bitrig.swirl.engine.RouteInterface
import app.bitrig.swirl.engine.RouteLine
import app.bitrig.swirl.engine.RouteReport
import app.bitrig.swirl.engine.RouteRules
import app.bitrig.swirl.engine.RouteState
import app.bitrig.swirl.engine.RouteWay
import app.bitrig.swirl.engine.TrafficGroup
import app.bitrig.swirl.engine.TrafficName
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.jsonPrimitive

/**
 * The route of the sample engine, for debug builds: a phone on Wi-Fi with a VPN, which the route takes for "only through the VPN".
 * It answers the same `route.` methods as Engine+Route.swift. In English, as samples are; nothing is saved and nothing connects.
 */
internal class DemoRoute {
  private var hasPassword = false
  private var report: RouteReport? = null

  private val wifi = RouteInterface("wlan0", "Wi-Fi (wlan0)", network = 100)
  private val vpn = RouteInterface("tun0", "VPN (tun0)", isVPN = true, network = 101)

  private val groups = listOf(
    TrafficGroup("torrents", "Torrents", listOf("outgoingPeers" to "Connections to peers", "incomingPeers" to "Connections from peers", "dht" to "DHT",
      "localDiscovery" to "Local Peer Discovery", "portMapping" to "Port forwarding", "webSeeds" to "Web seeds").map { TrafficName(it.first, it.second) }),
    TrafficGroup("trackers", "Trackers", listOf(TrafficName("trackers", "Trackers"))),
    TrafficGroup("web", "Web and feeds", listOf("web" to "Feeds and links", "linkPreviews" to "Looking at links", "webDownloads" to "Web downloads").map { TrafficName(it.first, it.second) }),
    TrafficGroup("video", "Video", listOf("mediaTools" to "Video and audio downloads", "mediaUpdates" to "Updates of the video tools", "playback" to "Playing from the web",
      "thumbnails" to "Preview pictures").map { TrafficName(it.first, it.second) }),
    TrafficGroup("cloud", "Cloud", listOf("cloud" to "Cloud services", "sftp" to "SFTP", "ftp" to "FTP", "smb" to "SMB").map { TrafficName(it.first, it.second) }),
    TrafficGroup("app", "The app itself", listOf("appUpdates" to "App updates", "remoteControl" to "Remote control").map { TrafficName(it.first, it.second) }),
  )

  fun rules(settings: Map<String, JsonElement>): RouteRules =
    (settings["route"] as? JsonObject)?.let { runCatching { EngineClient.json.decodeFromJsonElement(RouteRules.serializer(), it) }.getOrNull() } ?: RouteRules()

  fun state(settings: Map<String, JsonElement>): RouteState {
    val rules = rules(settings)
    val ways = groups.flatMap { it.kinds }.associate { kind -> kind.id to way(rules, kind.id) }
    return RouteState(
      lines = groups.map { group ->
        val way = ways[group.kinds.first().id] ?: RouteWay("direct")
        RouteLine(group.id, group.name, summary(way, rules), isWaiting = group.kinds.any { ways[it.id]?.way == "waiting" }, isOff = way.way == "off")
      },
      ways = ways, groups = groups, interfaces = listOf(wifi, vpn), candidates = listOf(vpn), vpn = vpn, hasPassword = hasPassword,
      // As Engine+Route.swift sends them too, under the names that remote control passes on.
      savedLogin = hasPassword, loginUnreadable = false,
      proxyProblems = rules.proxy?.takeIf { it.host.isBlank() }?.let { listOf("Enter the proxy’s address.") }.orEmpty(), report = report,
    )
  }

  private fun way(rules: RouteRules, kind: String): RouteWay {
    val choice = rules.kinds[kind] ?: rules.everything
    return when (choice.type) {
      RouteChoice.VPN -> if (kind == "localDiscovery") RouteWay("off", message = "It would show Swirl on the local network, so it’s off while everything goes through the VPN.")
        else RouteWay("interface", vpn.name, vpn.network)
      RouteChoice.INTERFACE -> RouteWay("interface", wifi.name, wifi.network)
      RouteChoice.PROXY -> when {
        rules.proxy == null -> RouteWay("waiting", message = "Waiting for a proxy. Set one up in the privacy settings.")
        kind == "incomingPeers" || kind == "localDiscovery" || kind == "portMapping" -> RouteWay("off", message = "This can’t go through a proxy, so it’s off.")
        else -> RouteWay("proxy")
      }
      RouteChoice.OFF -> RouteWay("off", message = "It’s turned off in the privacy settings.")
      else -> RouteWay("direct")
    }
  }

  private fun summary(way: RouteWay, rules: RouteRules) = when (way.way) {
    "interface" -> if (way.interfaceName == vpn.name) "Through the VPN “tun0”" else "Only through “wlan0”"
    "proxy" -> "Through the proxy ${rules.proxy?.host}:${rules.proxy?.port}"
    "direct" -> "Direct"
    else -> way.message.orEmpty()
  }

  /** The `route.` methods. Changes of the settings go through `settings`, which the engine then sends again. */
  fun answer(method: String, args: JsonObject, settings: Map<String, JsonElement>, change: (RouteRules) -> Unit): JsonElement {
    val rules = rules(settings)
    when (method) {
      "route.networks", "route.pickVPN", "route.stopTest" -> Unit
      "route.useInterface" -> change(rules.copy(everything = RouteChoice(RouteChoice.INTERFACE, InterfaceIdentity(wifi.name, "wifi", false, listOf("192.168.178.0/24")))))
      "route.setProxy" -> {
        val proxy = (args["proxy"] as? JsonObject)?.let { EngineClient.json.decodeFromJsonElement(ProxyServer.serializer(), it) }
        args["password"]?.jsonPrimitive?.contentOrNull?.let { hasPassword = it.isNotEmpty() }
        if (proxy == null || proxy.username.isEmpty()) hasPassword = false
        change(rules.copy(proxy = proxy))
      }
      "route.test" -> {
        report = RouteReport("outgoingPeers", 38, if (rules.everything.type == RouteChoice.DIRECT) "198.51.100.23" else "203.0.113.7", "Works", true)
        change(rules)
      }
      "route.relay" -> throw EngineException(null, "The sample engine has no relay.", "unavailable")
      "route.addException" -> {
        val added = exception(args["text"]?.jsonPrimitive?.contentOrNull.orEmpty())
          ?: throw EngineException(null, "Enter a name such as nas.local, a domain such as *.home.arpa, an address, or a network such as 192.168.1.0/24.", "malformed")
        if (added !in rules.exceptions) change(rules.copy(exceptions = rules.exceptions + added))
      }
      else -> throw EngineException(null, "The sample engine doesn’t know $method.", "unknownMethod")
    }
    return JsonNull
  }

  /** What the engine's own check would let through, roughly: a name, an address or a network. */
  private fun exception(text: String): RouteException? {
    val clean = text.trim().lowercase()
    if (clean.isEmpty() || clean.length > 253 || clean.any { it.isWhitespace() }) return null
    return when {
      clean.startsWith("*.") -> RouteException("domain", clean.removePrefix("*."))
      clean.contains('/') || clean.all { it.isDigit() || it == '.' || it == ':' } -> RouteException("network", clean)
      else -> RouteException("host", clean)
    }
  }
}
