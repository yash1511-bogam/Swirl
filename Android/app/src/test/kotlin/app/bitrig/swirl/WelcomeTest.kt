package app.bitrig.swirl

import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.unit.dp
import app.bitrig.swirl.ui.welcome.ArrowThrow
import app.bitrig.swirl.ui.welcome.CardShape
import app.bitrig.swirl.ui.welcome.Handwriting
import kotlin.math.abs
import kotlin.math.sin
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class WelcomeTest {
  private fun arrow() = ArrowThrow().apply {
    height = 1_000f
    drop()
  }

  private fun ArrowThrow.run(seconds: Float, rate: Int = 120, each: () -> Unit = {}) = repeat((seconds * rate).toInt()) {
    advance(1f / rate)
    each()
  }

  @Test fun theArrowComesToRest() {
    val arrow = arrow()
    assertFalse(arrow.hasLanded)
    arrow.run(1.1f)
    assertTrue(arrow.hasLanded)
    assertEquals(0f, arrow.y, 3f)
  }

  @Test fun itNeverJumps() {
    val arrow = arrow()
    var last = arrow.y
    var most = 0f
    val note = {
      most = maxOf(most, abs(arrow.y - last))
      last = arrow.y
    }
    arrow.run(3f, each = note)
    most = 0f
    // Taken in the middle of a breath, moved a little, and let go.
    arrow.take()
    arrow.run(0.05f, each = note)
    arrow.move(20f)
    arrow.run(0.02f)
    last = arrow.y
    assertFalse(arrow.release(0f))
    arrow.run(1f, each = note)
    assertTrue("$most", most < 6)
  }

  @Test fun aFlickIsEnoughAndAShortPullIsNot() {
    fun pulled(by: Float, velocity: Float) = arrow().run {
      run(2f)
      take()
      move(by)
      release(velocity)
    }
    assertFalse(pulled(60f, 0f))
    assertTrue(pulled(200f, 0f))
    assertTrue(pulled(40f, 1_500f))
    assertFalse(pulled(200f, -1_500f))
  }

  @Test fun itFallsFasterAndFaster() {
    val arrow = arrow()
    arrow.run(2f)
    arrow.toss()
    assertTrue(arrow.isFalling)
    arrow.run(0.15f)
    var last = arrow.speed
    arrow.run(0.4f) {
      assertTrue(arrow.speed > last)
      last = arrow.speed
    }
    assertTrue(arrow.pours)
  }

  @Test fun everyFrameRateFeelsTheSame() {
    val places = listOf(60, 90, 120).map { rate ->
      arrow().run {
        run(2f, rate)
        toss()
        run(0.4f, rate)
        y
      }
    }
    assertTrue("$places", places.max() - places.min() < 40)
  }

  @Test fun cardsFitTheirRoom() {
    val phone = CardShape.fitting(345.dp, 364.dp)
    assertFalse(phone.isWide || phone.isRoomy)
    val tablet = CardShape.fitting(752.dp, 800.dp)
    assertTrue(!tablet.isWide && tablet.isRoomy && tablet.width == 480.dp)
    val lying = CardShape.fitting(1_100.dp, 390.dp)
    assertTrue(lying.isWide && lying.isRoomy && lying.width < 760.dp)
    // With large text the words need all of the width.
    assertFalse(CardShape.fitting(1_100.dp, 390.dp, isLargeText = true).isWide)
    for (width in 260..1_300 step 40) for (height in 150..1_100 step 50) {
      val shape = CardShape.fitting(width.dp, height.dp)
      assertTrue("$width x $height: $shape", shape.width <= width.dp && shape.height <= maxOf(height, 160).dp && shape.sign <= shape.field && shape.field < shape.height || shape.isWide)
    }
  }

  @Test fun theWritingKeepsItsShape() {
    val curve = List(2_000) { Offset(it * 0.5f, 100 * sin(it / 160f)) }
    val few = Handwriting.simplified(curve)
    assertTrue("${few.size}", few.size < 120)
    assertEquals(curve.first(), few.first())
    assertEquals(curve.last(), few.last())
  }
}
