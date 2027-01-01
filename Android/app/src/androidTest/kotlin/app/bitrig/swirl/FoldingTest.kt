package app.bitrig.swirl

import android.app.Activity
import androidx.window.layout.FoldingFeature
import androidx.window.layout.WindowInfoTracker
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeoutOrNull
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Assume.assumeTrue
import org.junit.Test

/**
 * A foldable folded in the middle, opened, closed and opened again while Swirl is in front: the app stays, sees each
 * pose, and its transfers and engine are as they were. With `-e swirl.link <magnet link>` a real transfer runs through it
 * and keeps what arrived. Skipped on devices that don't fold. See Docs/BUILDING.md.
 */
class FoldingTest {
  /** The device's own names for its poses, from `cmd device_state print-states`. */
  private fun state(states: String, vararg names: String): String? =
    names.firstNotNullOfOrNull { name -> Regex("identifier=(\\d+), name='$name'").find(states)?.groupValues?.get(1) }

  private fun pose(activity: Activity, halfOpened: Boolean): Boolean = runBlocking {
    withTimeoutOrNull(15_000) {
      WindowInfoTracker.getOrCreate(activity).windowLayoutInfo(activity).first { info ->
        val fold = info.displayFeatures.filterIsInstance<FoldingFeature>().firstOrNull()
        if (halfOpened) fold?.state == FoldingFeature.State.HALF_OPENED else fold == null || fold.state == FoldingFeature.State.FLAT
      }
    } != null
  }

  @Test
  fun foldingInTheMiddleKeepsEverything() {
    val states = Device.shell("cmd device_state print-states")
    val half = state(states, "HALF_OPENED", "HALF_FOLDED", "TABLETOP")
    val open = state(states, "OPENED", "OPEN", "UNFOLDED")
    val closed = state(states, "CLOSED", "FOLDED")
    assumeTrue("This device doesn't fold", half != null && open != null)
    val activity = Device.launch()
    val id = Device.link?.let { Device.addLink() }
    val before = Device.swirl.transfers.state.value.torrents.map { it.id }.toSet()
    val arrived = id?.let { Device.downloaded(it) } ?: 0
    try {
      Device.shell("cmd device_state state $open")
      for (step in listOfNotNull(half, open, half, closed, open)) {
        Device.shell("cmd device_state state $step")
        Thread.sleep(2_000)
        if (step == half) assertTrue("The fold in the middle isn't seen", pose(activity, halfOpened = true))
        if (step == open) assertTrue("Opened flat isn't seen", pose(activity, halfOpened = false))
        assertFalse("Folding ended the app", activity.isFinishing || activity.isDestroyed)
      }
    } finally {
      Device.shell("cmd device_state state reset")
    }
    // Everything is as it was, and the engine still answers.
    Device.call("settings.get")
    assertEquals(before, Device.swirl.transfers.state.value.torrents.map { it.id }.toSet())
    id?.let {
      assertTrue(Device.downloaded(it) >= arrived)
      Device.remove(it)
    }
  }
}
