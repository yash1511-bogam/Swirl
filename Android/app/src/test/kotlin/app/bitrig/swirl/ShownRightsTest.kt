package app.bitrig.swirl

import app.bitrig.swirl.engine.remote.RemoteRight
import app.bitrig.swirl.engine.remote.RemoteRights
import app.bitrig.swirl.ui.RemovalRights
import app.bitrig.swirl.ui.feeds.FeedRights
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/** What removing transfers and the feeds' pages offer on a server that's shown: never what the server would refuse, by its own table. */
class ShownRightsTest {
  private val none = JsonObject(emptyMap())

  @Test fun removingAsksOnlyWhatTheServerAllows() {
    for (right in RemoteRight.entries) for (isInCloud in listOf(false, true)) {
      val rights = RemovalRights.of(right, isInCloud)
      val plain = JsonObject(mapOf("deleteData" to JsonPrimitive(rights.takesUnfinished)))
      if (rights.canRemove) assertTrue("$right", right >= RemoteRights.needs("torrent.remove", plain)!!)
      assertEquals("$right", right >= RemoteRights.needs("torrent.remove", JsonObject(mapOf("deleteFiles" to JsonPrimitive(true))))!!, rights.canDeleteData)
    }
  }

  @Test fun aDeviceThatOnlyControlsStillRemovesWhatWentToTheCloud() {
    val rights = RemovalRights.of(RemoteRight.control, isInCloud = true)
    assertTrue(rights.canRemove)
    assertFalse(rights.takesUnfinished)
    assertFalse(rights.canDeleteData)
    assertFalse(RemovalRights.of(RemoteRight.add, isInCloud = false).canRemove)
  }

  /** This device's own transfers, which have every right. */
  @Test fun whatsUnfinishedInTheCloudGoesWithItsTransfer() {
    assertTrue(RemovalRights.of(RemoteRight.manage, isInCloud = true).takesUnfinished)
    assertFalse(RemovalRights.of(RemoteRight.manage, isInCloud = false).takesUnfinished)
  }

  @Test fun feedsOfferWhatTheServerAllows() {
    for (right in RemoteRight.entries) {
      val rights = FeedRights.of(right)
      assertEquals("$right", right >= RemoteRights.needs("feed.download", none)!!, rights.downloads)
      for (method in listOf("feed.markRead", "feed.markAllRead", "feed.refresh", "feed.refreshAll")) assertEquals("$method $right", right >= RemoteRights.needs(method, none)!!, rights.marks)
      for (method in listOf(
        "feed.add", "feed.remove", "feed.setInterval", "feed.login.set", "feed.login.remove", "feed.rule.save", "feed.rule.remove", "feed.rule.setEnabled",
        "feed.rule.move", "feed.rule.clearHistory", "feed.rule.resetEpisodes", "feed.opml.import",
      )) assertEquals("$method $right", right >= RemoteRights.needs(method, none)!!, rights.changes)
    }
  }
}
