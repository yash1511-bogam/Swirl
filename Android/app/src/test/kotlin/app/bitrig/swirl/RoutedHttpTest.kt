package app.bitrig.swirl

import androidx.media3.common.C
import app.bitrig.swirl.engine.RelayAccess
import app.bitrig.swirl.engine.RouteChoice
import app.bitrig.swirl.engine.RouteRules
import app.bitrig.swirl.engine.RouteState
import app.bitrig.swirl.engine.RouteWay
import app.bitrig.swirl.engine.TrafficKind
import app.bitrig.swirl.player.RoutedDataSource
import app.bitrig.swirl.system.RouteClosed
import app.bitrig.swirl.system.RouteNetwork
import app.bitrig.swirl.system.RouteNetwork.Decision
import app.bitrig.swirl.system.RouteNetwork.Way
import app.bitrig.swirl.system.RoutedHttp
import app.bitrig.swirl.system.Updates
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.net.UnknownHostException

/** What Kotlin's own connections do: what's on this device goes as it is, everything else only the way the engine says. */
class RoutedHttpTest {
  /** The kinds Kotlin loads itself. */
  private val own = listOf(TrafficKind.AppUpdates, TrafficKind.Thumbnails, TrafficKind.LinkPreviews, TrafficKind.Playback)

  @Test
  fun onlyThisDeviceGoesAsItIs() {
    listOf(
      "/storage/emulated/0/Movies/film.mkv", "file:///data/user/0/film.mp4", "content://media/external/video/media/1", "http://127.0.0.1:40123/stream/1",
      "http://127.255.0.9/x", "http://[::1]:8080/a.m3u8", "http://localhost:9000/x", "HTTP://LOCALHOST/x",
    ).forEach { assertTrue(it, RoutedHttp.isOnThisDevice(it)) }
    listOf(
      "https://cdn.example.com/film.mp4", "http://127.0.0.1.example.com/x", "http://128.0.0.1/x", "http://192.168.1.2/x", "http://[2001:db8::1]/x",
      "http://127.0.0.256/x", "rtsp://127.0.0.1/live", "not an address", "",
      // Only the name itself: what's under it is looked up with the network's name server, and mustn't go direct while everything else waits.
      "http://x.localhost/a", "http://app.localhost:9000/x", "HTTPS://EVIL.LOCALHOST/x", "http://localhost.example.com/x",
    ).forEach { assertFalse(it, RoutedHttp.isOnThisDevice(it)) }
  }

  @Test
  fun readsLoopbackOnlyInNumbers() {
    assertTrue(RoutedHttp.isLoopback("127.0.0.1"))
    assertTrue(RoutedHttp.isLoopback("::1"))
    assertFalse(RoutedHttp.isLoopback("127.0.0"))
    assertFalse(RoutedHttp.isLoopback("127.0.0.01x"))
    assertFalse(RoutedHttp.isLoopback("127.0.0.+1"))
    assertFalse(RoutedHttp.isLoopback("127.0.-0.1"))
    assertFalse(RoutedHttp.isLoopback("localhost"))
    assertFalse(RoutedHttp.isLoopback("x.localhost"))
  }

  /** A connection may only stay while the engine still says what it was made with. */
  @Test
  fun aWayFitsOnlyItsOwnDecision() {
    val proxied = Way.Proxied(RelayAccess(40123, "thumbnails", "s3cret"))
    assertTrue(RoutedHttp.fits(Way.Direct, Decision.Direct))
    assertTrue(RoutedHttp.fits(proxied, Decision.Proxied))
    assertFalse(RoutedHttp.fits(Way.Direct, Decision.Proxied))
    assertFalse(RoutedHttp.fits(Way.Direct, Decision.Bound(4242L, "tun0")))
    assertFalse(RoutedHttp.fits(proxied, Decision.Direct))
    assertFalse(RoutedHttp.fits(proxied, Decision.Bound(4242L, "tun0")))
    assertFalse(RoutedHttp.fits(Way.Waiting(null), Decision.Waiting(null)))
    assertFalse(RoutedHttp.fits(Way.Off(null), Decision.Off(null)))
  }

  /** Before the engine says anything, Kotlin's own kinds only go when their choice is direct, and never another way. */
  @Test
  fun ownKindsAreClosedUntilTheEngineSays() {
    val vpn = RouteRules(RouteChoice(RouteChoice.VPN), kinds = mapOf(TrafficKind.Thumbnails.id to RouteChoice(RouteChoice.DIRECT)))
    assertEquals(
      listOf(Decision.Waiting(null), Decision.Direct, Decision.Waiting(null), Decision.Waiting(null)),
      own.map { RouteNetwork.decide(null, vpn, it) })
    assertEquals(List(own.size) { Decision.Direct }, own.map { RouteNetwork.decide(null, RouteRules(), it) })
    val off = RouteRules(RouteChoice(RouteChoice.OFF))
    assertEquals(List(own.size) { Decision.Off(null) }, own.map { RouteNetwork.decide(null, off, it) })
  }

  /** Once it has, each kind takes its own way: the player through the relay while app updates are bound to the VPN, say. */
  @Test
  fun ownKindsFollowTheEngine() {
    val state = RouteState(
      ways = mapOf(
        TrafficKind.AppUpdates.id to RouteWay("interface", "tun0", 77L),
        TrafficKind.Thumbnails.id to RouteWay("direct"),
        TrafficKind.LinkPreviews.id to RouteWay("off", message = "It’s turned off in the privacy settings."),
        TrafficKind.Playback.id to RouteWay("proxy"),
      ))
    val rules = RouteRules(RouteChoice(RouteChoice.DIRECT))
    assertEquals(
      listOf(Decision.Bound(77L, "tun0"), Decision.Direct, Decision.Off("It’s turned off in the privacy settings."), Decision.Proxied),
      own.map { RouteNetwork.decide(state, rules, it) })
  }

  @Test
  fun asksForThePartThePlayerWants() {
    val unset = C.LENGTH_UNSET.toLong()
    assertNull(RoutedDataSource.range(0, unset))
    assertEquals("bytes=100-", RoutedDataSource.range(100, unset))
    assertEquals("bytes=0-99", RoutedDataSource.range(0, 100))
    assertEquals("bytes=1000-1499", RoutedDataSource.range(1000, 500))
  }

  /** What the route says isn't a problem with the internet connection, and the update row shows it as it is. */
  @Test
  fun theRouteSaysWhyByItself() {
    assertFalse(Updates.isOffline(RouteClosed("Waiting for the VPN. Swirl only connects through it.")))
    assertTrue(Updates.isOffline(UnknownHostException("api.github.com")))
  }
}
