package app.bitrig.swirl

import app.bitrig.swirl.service.LiveUpdate
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class LiveUpdateTest {
  @Test fun theIconNeverSaysMoreThanIsTrue() {
    assertEquals(0, LiveUpdate.iconLevel(null))
    assertEquals(0, LiveUpdate.iconLevel(0.0))
    assertEquals(50, LiveUpdate.iconLevel(1.0))
    assertTrue(LiveUpdate.iconLevel(0.001) > 0)
    assertTrue(LiveUpdate.iconLevel(0.999) < 50)
    val levels = (0..1000).map { LiveUpdate.iconLevel(it / 1000.0) }
    assertEquals(levels.sorted(), levels)
  }
}
