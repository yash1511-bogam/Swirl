package app.bitrig.swirl

import androidx.compose.ui.geometry.Offset
import app.bitrig.swirl.feel.Push
import app.bitrig.swirl.feel.Trace
import app.bitrig.swirl.feel.pace
import app.bitrig.swirl.feel.push
import org.junit.Assert.assertEquals
import org.junit.Test

/** A short message goes when it's pushed, and stays when it was only touched. */
class PushTest {
  @Test
  fun aQuickPushToEitherSideIsEnough() {
    assertEquals(Push.Aside, push(true, 20f, 900f))
    assertEquals(Push.Aside, push(true, -20f, -900f))
  }

  @Test
  fun aSlowOneHasToGoACentimetre() {
    assertEquals(Push.Stay, push(true, 30f, 0f))
    assertEquals(Push.Aside, push(true, 53f, 0f))
    assertEquals(Push.Aside, push(true, -53f, 90f))
  }

  @Test
  fun turningBackKeepsIt() = assertEquals(Push.Stay, push(true, 40f, -900f))

  @Test
  fun aFlickOfTwoPointsIsFast() = assertEquals(2800f, pace(listOf(Trace(0, Offset.Zero), Trace(50, Offset(140f, 0f))), 50).x, 1f)

  @Test
  fun pointsThatComeLateStillCount() = assertEquals(2000f, pace(listOf(Trace(0, Offset.Zero), Trace(20, Offset(40f, 0f)), Trace(90, Offset(180f, 0f))), 90).x, 1f)

  @Test
  fun onlyTheEndOfALongWayCounts() {
    val slowThenFast = listOf(Trace(0, Offset.Zero), Trace(900, Offset(90f, 0f)), Trace(1000, Offset(290f, 0f)))
    assertEquals(2000f, pace(slowThenFast, 1000).x, 1f)
    // It went far, and then lay still.
    assertEquals(0f, pace(slowThenFast, 1200).x, 1f)
  }

  @Test
  fun backToTheEdge() {
    assertEquals(Push.Back, push(false, 6f, 700f))
    assertEquals(Push.Back, push(false, 40f, 0f))
    assertEquals(Push.Stay, push(false, 4f, 0f))
    // Away from its edge there's nowhere to go.
    assertEquals(Push.Stay, push(false, -80f, -900f))
  }
}
