package app.bitrig.swirl

import app.bitrig.swirl.feel.Push
import app.bitrig.swirl.feel.push
import org.junit.Assert.assertEquals
import org.junit.Test

/** A short message goes when it's pushed, and stays when it was only touched. */
class PushTest {
  @Test
  fun aQuickPushToEitherSideIsEnough() {
    assertEquals(Push.Aside, push(true, 20f, 900f, 300f))
    assertEquals(Push.Aside, push(true, -20f, -900f, 300f))
  }

  @Test
  fun aSlowOneHasToGoFar() {
    assertEquals(Push.Stay, push(true, 60f, 0f, 300f))
    assertEquals(Push.Aside, push(true, 120f, 0f, 300f))
  }

  @Test
  fun turningBackKeepsIt() = assertEquals(Push.Stay, push(true, 40f, -900f, 300f))

  @Test
  fun backToTheEdge() {
    assertEquals(Push.Back, push(false, 6f, 700f, 300f))
    assertEquals(Push.Back, push(false, 40f, 0f, 300f))
    assertEquals(Push.Stay, push(false, 4f, 0f, 300f))
    // Away from its edge there's nowhere to go.
    assertEquals(Push.Stay, push(false, -80f, -900f, 300f))
  }
}
