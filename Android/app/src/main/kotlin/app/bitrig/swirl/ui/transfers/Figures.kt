package app.bitrig.swirl.ui.transfers

import androidx.annotation.DrawableRes
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.text.TextAutoSize
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.CornerRadius
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Rect
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.colorspace.ColorSpaces
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import app.bitrig.swirl.ui.add.captionStyle
import app.bitrig.swirl.ui.parts.ArrowArtwork
import app.bitrig.swirl.ui.parts.hasLargeText

/** A number that matters, with what it is below it. */
class Figure(val title: String, val value: String, @param:DrawableRes val icon: Int? = null, val color: Color = Color.Unspecified)

/** Numbers in three columns, or in two when the words are very large. */
@Composable
fun Figures(all: List<Figure>, modifier: Modifier = Modifier, columns: Int = if (hasLargeText) 2 else 3, spacing: Dp = 12.dp) {
  Column(modifier.fillMaxWidth(), Arrangement.spacedBy(spacing)) {
    all.chunked(columns).forEach { line ->
      Row(horizontalArrangement = Arrangement.spacedBy(12.dp)) {
        line.forEach { FigureView(it, Modifier.weight(1f)) }
        repeat(columns - line.size) { Spacer(Modifier.weight(1f)) }
      }
    }
  }
}

@Composable
private fun FigureView(figure: Figure, modifier: Modifier) {
  // Numbers get smaller before they lose their end.
  val large = MaterialTheme.typography.titleMedium.copy(fontSize = 16.sp, lineHeight = 21.sp, fontFeatureSettings = "tnum")
  Column(modifier.semantics(mergeDescendants = true) {}, Arrangement.spacedBy(2.dp)) {
    Row(horizontalArrangement = Arrangement.spacedBy(3.dp), verticalAlignment = Alignment.CenterVertically) {
      if (figure.icon != null) Icon(painterResource(figure.icon), null, Modifier.size(16.dp), figure.color)
      Text(figure.value, Modifier.weight(1f), style = large, maxLines = 1, autoSize = TextAutoSize.StepBased(8.sp, large.fontSize, 0.5.sp))
    }
    Text(figure.title, color = MaterialTheme.colorScheme.onSurfaceVariant, style = captionStyle, maxLines = 1, autoSize = TextAutoSize.StepBased(7.sp, captionStyle.fontSize, 0.5.sp))
  }
}

private fun p3(r: Double, g: Double, b: Double) = Color(r.toFloat(), g.toFloat(), b.toFloat(), 1f, ColorSpaces.DisplayP3)
private val iconBack = listOf(p3(0.17, 0.17, 0.19), p3(0.05, 0.05, 0.06))

/** Swirl's icon filling up from the tip of its arrow. The same as Shared/FillingAppIcon.swift. */
@Composable
fun FillingAppIcon(progress: Double?, size: Dp, modifier: Modifier = Modifier) {
  // What has begun shows a little, and what isn't finished never looks full.
  val level = when {
    progress == null || !progress.isFinite() || progress <= 0 -> 0f
    progress >= 1 -> 1f
    else -> progress.toFloat().coerceIn(0.1f, 0.94f)
  }
  Canvas(modifier.size(size).clearAndSetSemantics {}) {
    val side = this.size.minDimension
    drawRoundRect(Brush.verticalGradient(iconBack), cornerRadius = CornerRadius(side * 0.235f))
    val edge = side * 0.76f
    val rect = Rect(Offset(center.x - edge / 2, center.y - edge / 2), Size(edge, edge))
    with(ArrowArtwork) {
      if (level < 1) arrows(rect, plain = Color.White.copy(alpha = 0.45f))
      arrows(rect, level)
    }
  }
}
