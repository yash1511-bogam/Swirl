package app.bitrig.swirl

import app.bitrig.swirl.engine.EngineClient
import app.bitrig.swirl.engine.NetworkChoice
import app.bitrig.swirl.engine.ProxyServer
import app.bitrig.swirl.engine.RelayAccess
import app.bitrig.swirl.engine.RouteChoice
import app.bitrig.swirl.engine.RouteRules
import app.bitrig.swirl.engine.RouteState
import app.bitrig.swirl.engine.RouteWay
import app.bitrig.swirl.engine.TrafficKind
import app.bitrig.swirl.system.RouteNetwork
import app.bitrig.swirl.system.RouteNetwork.Decision
import kotlinx.serialization.json.JsonObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.util.Base64

/** The route's settings as the engine writes them, the simple switch, and what Kotlin's own connections may do before and after the engine said. */
class RouteTest {
  /** What NetworkRoute's `RouteRules` encodes, with a proxy that's only reached through the VPN. */
  private val engineJson = """
    {"everything":{"type":"proxy"},
     "kinds":{"cloud":{"type":"direct"},"dht":{"type":"interface","interface":{"name":"wlan0","medium":"wifi","isVPN":false,"networks":["192.168.1.0/24"]}}},
     "proxy":{"id":"6F9619FF-8B86-D011-B42D-00C04FC964FF","kind":"socks5","host":"proxy.example","port":1080,"username":"me","network":{"type":"vpn"}},
     "exceptions":[{"type":"localNetwork"},{"type":"host","value":"nas.local"},{"type":"domain","value":"home.arpa"}],
     "somethingNewer":true}
  """.trimIndent()

  private fun rules(text: String) = EngineClient.json.decodeFromString(RouteRules.serializer(), text)

  @Test
  fun readsWhatTheEngineWrites() {
    val rules = rules(engineJson)
    assertEquals(RouteChoice.PROXY, rules.everything.type)
    assertEquals("wlan0", rules.kinds["dht"]?.network?.name)
    assertEquals(RouteChoice.DIRECT, rules.choice(TrafficKind.Cloud).type)
    assertEquals(RouteChoice.PROXY, rules.choice(TrafficKind.AppUpdates).type)
    assertEquals("vpn", rules.proxy?.network?.type)
    assertTrue(rules.isOnlyVpn)
    assertTrue(rules.usesProxy)
    assertTrue(rules.allowsLocalNetwork)
    assertEquals(listOf("", "nas.local", "*.home.arpa"), rules.exceptions.map { it.text })

    // What Kotlin sends back reads the same, with the engine's names for its keys and no password anywhere.
    val written = EngineClient.json.encodeToString(RouteRules.serializer(), rules)
    assertTrue("\"interface\":{" in written)
    assertFalse("password" in written)
    assertEquals(rules, rules(written))
  }

  @Test
  fun settingsFromBeforeAreDirect() {
    val rules = rules("{}")
    assertTrue(rules.isDirect)
    assertFalse(rules.isOnlyVpn)
    assertNull(rules.proxy)
  }

  @Test
  fun onlyVpnIsOneSwitch() {
    val direct = RouteRules()
    val vpn = direct.withOnlyVpn(true)
    assertEquals(RouteChoice.VPN, vpn.everything.type)
    assertTrue(vpn.isOnlyVpn)
    assertEquals(RouteChoice.DIRECT, vpn.withOnlyVpn(false).everything.type)

    val proxied = RouteRules(RouteChoice(RouteChoice.PROXY), proxy = ProxyServer(host = "proxy.example"))
    val inside = proxied.withOnlyVpn(true)
    assertEquals(RouteChoice.PROXY, inside.everything.type)
    assertEquals(RouteChoice.VPN, inside.proxy?.network?.type)
    assertEquals("automatic", inside.withOnlyVpn(false).proxy?.network?.type)

    // Off stays off when the switch goes off.
    val off = RouteRules(RouteChoice(RouteChoice.OFF))
    assertEquals(RouteChoice.OFF, off.withOnlyVpn(false).everything.type)
  }

  @Test
  fun localNetworkIsOneSwitch() {
    val rules = rules(engineJson).withLocalNetwork(false)
    assertFalse(rules.allowsLocalNetwork)
    assertEquals(2, rules.exceptions.size)
    val again = rules.withLocalNetwork(true).withLocalNetwork(true)
    assertEquals(1, again.exceptions.count { it.type == "localNetwork" })
    assertEquals("localNetwork", again.exceptions.first().type)
  }

  @Test
  fun closedUntilTheEngineSays() {
    val vpn = RouteRules(RouteChoice(RouteChoice.VPN), kinds = mapOf(TrafficKind.Thumbnails.id to RouteChoice(), TrafficKind.LinkPreviews.id to RouteChoice(RouteChoice.OFF)))
    assertEquals(Decision.Waiting(null), RouteNetwork.decide(null, vpn, TrafficKind.AppUpdates))
    assertEquals(Decision.Direct, RouteNetwork.decide(null, vpn, TrafficKind.Thumbnails))
    assertEquals(Decision.Off(null), RouteNetwork.decide(null, vpn, TrafficKind.LinkPreviews))
    assertEquals(Decision.Direct, RouteNetwork.decide(null, RouteRules(), TrafficKind.AppUpdates))
    // A state without this kind, such as before the first event, is the same as none.
    assertEquals(Decision.Waiting(null), RouteNetwork.decide(RouteState(), vpn, TrafficKind.Playback))
  }

  @Test
  fun followsWhatTheEngineSays() {
    val state = RouteState(
      ways = mapOf(
        TrafficKind.AppUpdates.id to RouteWay("interface", "tun0", 4242L),
        TrafficKind.Thumbnails.id to RouteWay("proxy"),
        TrafficKind.LinkPreviews.id to RouteWay("waiting", message = "Waiting for the VPN. Swirl only connects through it."),
        TrafficKind.Playback.id to RouteWay("off", message = "It’s turned off in the privacy settings."),
        TrafficKind.Web.id to RouteWay("interface"),
        TrafficKind.Cloud.id to RouteWay("direct"),
      ))
    val rules = RouteRules(RouteChoice(RouteChoice.VPN))
    assertEquals(Decision.Bound(4242L, "tun0"), RouteNetwork.decide(state, rules, TrafficKind.AppUpdates))
    assertEquals(Decision.Proxied, RouteNetwork.decide(state, rules, TrafficKind.Thumbnails))
    assertEquals(Decision.Waiting("Waiting for the VPN. Swirl only connects through it."), RouteNetwork.decide(state, rules, TrafficKind.LinkPreviews))
    assertEquals(Decision.Off("It’s turned off in the privacy settings."), RouteNetwork.decide(state, rules, TrafficKind.Playback))
    // Bound to nothing it can name, it waits rather than going another way.
    assertEquals(Decision.Waiting(null), RouteNetwork.decide(state, rules, TrafficKind.Web))
    assertEquals(Decision.Direct, RouteNetwork.decide(state, rules, TrafficKind.Cloud))
  }

  @Test
  fun relayAccessKeepsItsPassword() {
    val way = RouteNetwork.Way.Proxied(RelayAccess(40123, "appUpdates", "s3cret"))
    assertEquals("Basic " + Base64.getEncoder().encodeToString("appUpdates:s3cret".toByteArray()), way.authorization)
    assertEquals("http://appUpdates:s3cret@127.0.0.1:40123", way.proxyUrl)
    assertFalse("s3cret" in way.toString())
    assertTrue(way.mayGo)
    assertFalse(RouteNetwork.Way.Waiting(null).mayGo)
  }

  @Test
  fun proxiesGoToTheEngineWithoutAPassword() {
    val proxy = ProxyServer(kind = "http", host = "proxy.example", port = 8080, username = "me", network = NetworkChoice(RouteChoice.VPN))
    val sent = EngineClient.json.encodeToJsonElement(ProxyServer.serializer(), proxy) as JsonObject
    assertEquals(setOf("id", "kind", "host", "port", "username", "network"), sent.keys)
    assertEquals(8080, ProxyServer.usualPort("http"))
    assertEquals(443, ProxyServer.usualPort("https"))
    assertEquals("SOCKS5", ProxyServer.kindName("socks5"))
    assertEquals("HTTPS", ProxyServer.kindName("https"))
    assertEquals(listOf("socks5", "http", "https"), ProxyServer.kinds)
  }
}
