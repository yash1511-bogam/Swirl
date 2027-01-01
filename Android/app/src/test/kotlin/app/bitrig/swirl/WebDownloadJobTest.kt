package app.bitrig.swirl

import app.bitrig.swirl.engine.WebDownload
import app.bitrig.swirl.engine.WebState
import app.bitrig.swirl.engine.remote.OwnState
import app.bitrig.swirl.service.WebDownloadRules
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/** What the web downloads job decides: which downloads it takes, when it has work, and what's left for it. */
class WebDownloadJobTest {
  private val loading = WebDownload("a", name = "disk.img", state = WebDownload.State.downloading, size = 1_000, received = 400)
  private val waiting = WebDownload("b", name = "app.dmg", state = WebDownload.State.queued, size = 500, received = 0)
  private val unknownSize = WebDownload("c", name = "stream.bin", state = WebDownload.State.downloading, size = null, received = 300)
  private val paused = WebDownload("d", name = "film.mkv", state = WebDownload.State.paused, size = 2_000, received = 100)
  private val held = WebDownload("e", name = "notes.zip", state = WebDownload.State.paused, size = 700, received = 0, isHeld = true)
  private val done = WebDownload("f", name = "report.pdf", state = WebDownload.State.done, size = 900, received = 900)

  @Test fun onlyFromAndroid14() {
    assertFalse(WebDownloadRules.usesJob(33))
    assertTrue(WebDownloadRules.usesJob(34))
    assertTrue(WebDownloadRules.usesJob(36))
  }

  @Test fun itTakesFilesOfAKnownSizeThatLoadOrWaitForTheirTurn() {
    assertTrue(WebDownloadRules.covers(loading))
    assertTrue(WebDownloadRules.covers(waiting))
    // The server doesn't say how large it is: the transfer service keeps it going.
    assertFalse(WebDownloadRules.covers(unknownSize))
    assertFalse(WebDownloadRules.covers(paused))
    assertFalse(WebDownloadRules.covers(held))
    assertFalse(WebDownloadRules.covers(done))
  }

  @Test fun workIsOnlyThereOnceTheEngineSaidWhatThereIs() {
    assertFalse(WebDownloadRules.hasWork(WebState(listOf(loading), hasLoaded = false)))
    assertTrue(WebDownloadRules.hasWork(WebState(listOf(loading), hasLoaded = true)))
    assertFalse(WebDownloadRules.hasWork(WebState(listOf(unknownSize, paused, held, done), hasLoaded = true)))
    assertFalse(WebDownloadRules.hasWork(WebState(hasLoaded = true)))
  }

  @Test fun remainingCountsWhatsLeftOfWhatItTakes() {
    val state = WebState(listOf(loading, waiting, unknownSize, paused, done), hasLoaded = true)
    assertEquals(600L + 500L, WebDownloadRules.remaining(state))
    // More received than the size says never counts as less than nothing.
    assertEquals(0L, WebDownloadRules.remaining(WebState(listOf(loading.copy(received = 5_000)), hasLoaded = true)))
  }

  /** The job goes by this phone's own downloads, as EngineSwitch keeps the engine's text, whatever a server shows. */
  @Test fun itReadsThisPhonesOwnDownloads() {
    val own = OwnState(WebState.serializer())
    val phone = own.read("""{"downloads":[{"id":"a","name":"disk.img","state":"downloading","size":1000,"received":400,"speedLimit":524288}],"hasLoaded":true}""")
    assertTrue(WebDownloadRules.hasWork(phone ?: WebState()))
    assertEquals(600L, WebDownloadRules.remaining(phone ?: WebState()))
    assertEquals(524_288L, phone?.downloads?.single()?.speedLimit)
    // Nothing said yet, or damaged text, is no work.
    assertNull(own.read(null))
    assertFalse(WebDownloadRules.hasWork(own.read("""{"downloads":[""") ?: WebState()))
  }
}
