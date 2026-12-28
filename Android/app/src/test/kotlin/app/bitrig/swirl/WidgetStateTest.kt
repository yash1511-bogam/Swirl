package app.bitrig.swirl

import app.bitrig.swirl.engine.Activity
import app.bitrig.swirl.engine.MediaItem
import app.bitrig.swirl.engine.Statistics
import app.bitrig.swirl.engine.Torrent
import app.bitrig.swirl.store.Transfers
import app.bitrig.swirl.widget.Widgets
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/** What the widgets show has to be what's going on: torrents, videos and music alike. */
class WidgetStateTest {
  private val torrent = Torrent("t", "Ubuntu", Activity.downloading, progress = 0.5, wantedSize = 1_000, downloadRate = 100.0, eta = 5.0)
  private val video = MediaItem("m", title = "Sintel", state = MediaItem.State.downloading, fraction = 0.25, totalBytes = 1_000, bytesPerSecond = 300.0, eta = 2.5)

  private fun state(torrents: List<Torrent>, media: List<MediaItem>) = Widgets.state(Transfers(torrents, Statistics(downloadRate = torrents.sumOf { it.downloadRate }), hasLoaded = true), media, isSlow = false, includesFinished = true)

  @Test
  fun aVideoCountsAsMuchAsATorrent() {
    val state = state(listOf(torrent), listOf(video))
    assertEquals(2, state.downloading)
    assertEquals(2, state.active)
    assertEquals(400.0, state.download, 0.01)
    assertEquals(0.375, state.progress!!, 0.001)
    // The faster one is first.
    assertEquals(listOf("Sintel", "Ubuntu"), state.transfers.map { it.name })
    assertEquals(listOf(true, false), state.transfers.map { it.isMedia })
    assertEquals(0.25, state.transfers.first().progress, 0.001)
  }

  @Test
  fun whatIsPausedCanBeResumed() {
    val state = state(listOf(torrent.copy(activity = Activity.paused, downloadRate = 0.0)), listOf(video.copy(state = MediaItem.State.paused, bytesPerSecond = 0.0)))
    assertEquals(2, state.paused)
    assertEquals(0, state.downloading)
    assertTrue(state.transfers.all { it.isPaused && !it.isMoving })
    assertEquals(null, state.progress)
  }

  @Test
  fun convertingIsNotStuck() {
    val row = state(emptyList(), listOf(video.copy(state = MediaItem.State.converting, fraction = null))).transfers.single()
    assertTrue(row.isConverting && row.isMoving)
    assertFalse(row.isUnknown)
  }

  @Test
  fun nothingArrivesOnceTheAppHasStopped() {
    val state = state(listOf(torrent), listOf(video))
    val later = state.now(state.updated + 300_000)
    assertEquals(0.0, later.download, 0.0)
    assertTrue(later.transfers.isNotEmpty() && later.transfers.all { it.eta == null && !it.isMoving })
    assertEquals(state, state.now(state.updated + 1_000))
  }

  @Test
  fun finishedVideosAreNoTransfers() = assertTrue(state(emptyList(), listOf(video.copy(state = MediaItem.State.finished))).transfers.isEmpty())
}
