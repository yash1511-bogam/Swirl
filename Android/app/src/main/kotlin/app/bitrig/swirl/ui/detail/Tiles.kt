package app.bitrig.swirl.ui.detail

import androidx.compose.ui.geometry.CornerRadius
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.drawscope.DrawScope
import androidx.compose.ui.graphics.drawscope.clipRect
import app.bitrig.swirl.engine.Pieces
import kotlin.math.max
import kotlin.math.min

/**
 * What a tile in the map of pieces says about the pieces that share it.
 * @property owned How much of them is there, from 0 to 1.
 * @property isComing Whether one of them is being downloaded now. That some are there and others aren't doesn't mean that.
 * @property copies How many others have them, compared to the piece that most have.
 */
data class Tile(val owned: Double, val isComing: Boolean, val copies: Double)

/** The tile number `index` of `count`. */
fun Pieces.tile(index: Int, count: Int, has: (Int) -> Boolean): Tile {
  val pieces = piecesOf(index, count)
  val number = pieces.count().toDouble()
  val most = max(availability.maxOrNull() ?: 1, 1).toDouble()
  return Tile(pieces.count(has) / number, pieces.any { it in downloading }, min(pieces.sumOf { availability.getOrElse(it) { 0 } } / number / most, 1.0))
}

/** Which pieces share a tile. */
fun Pieces.piecesOf(index: Int, count: Int): IntRange {
  val each = pieceCount.toDouble() / count
  val start = (index * each).toInt()
  return start until min(max(((index + 1) * each).toInt(), start + 1), pieceCount)
}

/** How strong the colours of the legend are. */
internal const val COMING = 0.45f
internal const val MISSING = 0.18f

/** Draws a tile in one of the three colours of the legend. One that has some of its pieces is filled that far. */
internal fun DrawScope.drawTile(tile: Tile, place: Offset, size: Size, corner: CornerRadius, color: Color, rest: Color) {
  val base = if (tile.owned >= 1) color else if (tile.isComing) color.copy(alpha = COMING) else rest.copy(alpha = (0.12 + 0.12 * tile.copies).toFloat())
  drawRoundRect(base, place, size, corner)
  if (tile.owned > 0 && tile.owned < 1 && !tile.isComing)
    clipRect(place.x, place.y + size.height * (1 - tile.owned).toFloat(), place.x + size.width, place.y + size.height) { drawRoundRect(color, place, size, corner) }
}
