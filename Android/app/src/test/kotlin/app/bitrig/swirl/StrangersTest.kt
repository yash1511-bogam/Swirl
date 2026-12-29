package app.bitrig.swirl

import app.bitrig.swirl.engine.FeedItem
import app.bitrig.swirl.engine.Upload
import app.bitrig.swirl.service.LiveUpdate
import app.bitrig.swirl.system.LocalNetwork
import app.bitrig.swirl.system.readUpTo
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.ByteArrayInputStream
import java.io.IOException

/** What other apps, feeds and web pages hand over. */
class StrangersTest {
  @Test fun onlyWebPagesOfFeedsAreOpened() {
    fun page(link: String?) = FeedItem("1", link = link).webPage
    assertEquals("https://example.org/a", page("https://example.org/a"))
    assertEquals("HTTP://example.org", page("HTTP://example.org"))
    for (link in listOf(null, "", "intent://scan/#Intent;scheme=zxing;end", "file:///data/data/app.bitrig.swirl/files", "content://app.bitrig.swirl.files/a", "tel:123", "javascript:alert(1)", " https://example.org"))
      assertNull(link, page(link))
  }

  @Test fun filesFromOtherAppsHaveALimit() {
    assertEquals(100_000, ByteArrayInputStream(ByteArray(100_000)).readUpTo(100_000).size)
    assertThrows(IOException::class.java) { ByteArrayInputStream(ByteArray(300_000)).readUpTo(100_000) }
  }

  /** Android would close the app in the middle of an upload if nothing said that it's busy. */
  @Test fun uploadsKeepTheAppRunning() {
    fun state(vararg uploads: Upload) = LiveUpdate.State(emptyList(), emptyList(), 0.0, 0.0, uploads = uploads.toList())
    assertFalse(state().isMoving)
    assertTrue(state(Upload("1", "a.mp4")).isMoving)
    assertFalse(state(Upload("1", "a.mp4", problem = "No access")).isMoving)
  }

  /** Android only asks about the local network when a server is there. */
  @Test fun serversNearbyAreRecognized() {
    for (server in listOf("192.168.1.5", "10.0.2.2", "172.20.0.1", "169.254.3.4", "100.100.1.2", "nas", "NAS.local", "sftp://me@nas.lan:2222/files", "fe80::1%wlan0", "[fd00::5]:22", "box.home.arpa.")) assertTrue(server, LocalNetwork.has(server))
    for (server in listOf("", "sftp.example.com", "8.8.8.8", "172.32.0.1", "100.128.0.1", "192.169.1.1", "2001:db8::1", "ftp://files.example.org:21", "localhost")) assertFalse(server, LocalNetwork.has(server))
  }
}
