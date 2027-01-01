package app.bitrig.swirl

import app.bitrig.swirl.engine.RelayAccess
import app.bitrig.swirl.engine.remote.ServerFinder
import app.bitrig.swirl.engine.remote.ServerFinder.Search
import app.bitrig.swirl.system.RouteNetwork.Way
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/** Finding servers nearby sends multicast DNS, so it only looks where remote control's way goes, and otherwise says why. */
class ServerFinderTest {
  @Test
  fun looksOnEveryNetworkWhileTheWayIsDirect() {
    assertNull(ServerFinder.whyNot(Way.Direct, 29))
    assertNull(ServerFinder.whyNot(Way.Direct, 36))
  }

  /** Through the proxy, while the way waits and while it's off, nothing is looked for, whatever the version of Android. */
  @Test
  fun looksNowhereTheWayDoesNotGo() {
    val waiting = "Waiting for the VPN. Swirl only connects through it."
    for (sdk in listOf(29, 33, 36)) {
      assertEquals(Search.ThroughProxy, ServerFinder.whyNot(Way.Proxied(RelayAccess(40123, "remoteControl", "s3cret")), sdk))
      assertEquals(Search.Waiting(waiting), ServerFinder.whyNot(Way.Waiting(waiting), sdk))
      assertEquals(Search.Waiting(null), ServerFinder.whyNot(Way.Waiting(null), sdk))
      assertEquals(Search.Off, ServerFinder.whyNot(Way.Off("It’s turned off in the privacy settings."), sdk))
    }
  }

  /** What `address` gives up on at once, and what it waits through. */
  @Test
  fun onlyTheRouteHoldsItBack() {
    assertFalse(Search.Idle.isHeldBack)
    assertFalse(Search.Looking.isHeldBack)
    listOf(Search.NeedsAndroid13, Search.ThroughProxy, Search.Waiting(null), Search.Off).forEach { assertTrue("$it", it.isHeldBack) }
  }
}
