package app.bitrig.swirl

import androidx.compose.ui.geometry.Offset
import app.bitrig.swirl.ui.welcome.ArrowMesh
import kotlin.math.PI
import kotlin.math.abs
import kotlin.math.cos
import kotlin.math.sin
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class ArrowMeshTest {
  /** An arrow that points down, with corners as sharp as they get. */
  private val arrow = listOf(374 to 192, 650 to 192, 650 to 484, 846 to 484, 512 to 842, 178 to 484, 374 to 484).map { (x, y) -> Offset(x.toFloat(), y.toFloat()) }

  private fun covered(points: List<Offset>) = ArrowMesh.triangles(points).chunked(3).sumOf { corners -> abs(ArrowMesh.area(corners.map { points[it] })).toDouble() }.toFloat()

  @Test fun trianglesFillTheWholeArrow() {
    for (points in listOf(arrow, arrow.reversed())) {
      assertEquals(3 * (points.size - 2), ArrowMesh.triangles(points).size)
      assertEquals(abs(ArrowMesh.area(points)), covered(points), 1f)
    }
  }

  @Test fun curvesKeepTheirShapeWithFewPoints() {
    val circle = List(720) { Offset(300 * cos(it * 2 * PI / 720).toFloat(), 300 * sin(it * 2 * PI / 720).toFloat()) }
    val few = ArrowMesh.simplified(circle)
    assertTrue("${few.size}", few.size in 40..200)
    assertEquals(1f, ArrowMesh.area(few) / ArrowMesh.area(circle), 0.002f)
    assertEquals(abs(ArrowMesh.area(few)), covered(few), 2f)
  }

  @Test fun straightLinesNeedNoPointsBetween() {
    val dense = arrow.indices.flatMap { index ->
      val a = arrow[index]
      val b = arrow[(index + 1) % arrow.size]
      List(50) { a + (b - a) * (it / 50f) }
    }
    assertTrue("${ArrowMesh.simplified(dense).size}", ArrowMesh.simplified(dense).size <= arrow.size + 1)
  }
}
