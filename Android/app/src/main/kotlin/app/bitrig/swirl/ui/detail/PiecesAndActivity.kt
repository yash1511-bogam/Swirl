package app.bitrig.swirl.ui.detail

import android.util.Base64
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.background
import androidx.compose.foundation.gestures.awaitEachGesture
import androidx.compose.foundation.gestures.awaitFirstDown
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.geometry.CornerRadius
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.Path
import androidx.compose.ui.graphics.StrokeCap
import androidx.compose.ui.graphics.StrokeJoin
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.res.pluralStringResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import app.bitrig.swirl.R
import app.bitrig.swirl.engine.Details
import app.bitrig.swirl.engine.Event
import app.bitrig.swirl.engine.Pieces
import app.bitrig.swirl.engine.SpeedSample
import app.bitrig.swirl.engine.Torrent
import app.bitrig.swirl.feel.LocalHaptics
import app.bitrig.swirl.system.Format
import app.bitrig.swirl.ui.parts.Centered
import app.bitrig.swirl.ui.parts.Empty
import app.bitrig.swirl.ui.parts.Group
import app.bitrig.swirl.ui.parts.InfoRow
import app.bitrig.swirl.ui.parts.card
import app.bitrig.swirl.ui.parts.readable
import app.bitrig.swirl.ui.theme.LocalStatusColors
import kotlin.math.ceil
import kotlin.math.max
import kotlin.math.min
import kotlin.math.roundToInt

@Composable
fun PiecesSection(torrent: Torrent, pieces: Pieces?) = SectionList {
  if (pieces == null || pieces.pieceCount == 0) {
    item { Centered { Empty(stringResource(R.string.no_pieces), "", icon = R.drawable.ic_pieces) } }
    return@SectionList
  }
  item {
    Column(Modifier.readable().clip(RoundedCornerShape(22.dp)).background(card).padding(16.dp), Arrangement.spacedBy(12.dp)) {
      PieceMap(pieces)
      Row(horizontalArrangement = Arrangement.spacedBy(16.dp)) {
        val color = LocalStatusColors.current.download
        Legend(color, stringResource(R.string.verified))
        Legend(color.copy(alpha = 0.45f), stringResource(R.string.downloading))
        Legend(MaterialTheme.colorScheme.outline.copy(alpha = 0.3f), stringResource(R.string.missing))
      }
    }
  }
  item {
    Group(modifier = Modifier.readable()) {
      row { InfoRow(stringResource(R.string.verified), stringResource(R.string.of_amount, Format.number(pieces.verified), Format.number(pieces.pieceCount))) }
      row { InfoRow(stringResource(R.string.piece_size), Format.bytes(pieces.pieceLength)) }
      row { InfoRow(stringResource(R.string.pieces_in_progress), Format.number(pieces.downloading.size)) }
      row { InfoRow(stringResource(R.string.availability), Format.ratio(torrent.availability)) }
    }
  }
}

@Composable
private fun Legend(color: Color, title: String) = Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
  Box(Modifier.size(12.dp).clip(RoundedCornerShape(3.dp)).background(color))
  Text(title, color = MaterialTheme.colorScheme.onSurfaceVariant, style = MaterialTheme.typography.labelMedium)
}

/** Every piece as a small square. Large torrents share one between several pieces. */
@Composable
private fun PieceMap(pieces: Pieces) {
  val have = remember(pieces.have) { runCatching { Base64.decode(pieces.have, Base64.DEFAULT) }.getOrDefault(ByteArray(0)) }
  val color = LocalStatusColors.current.download
  val empty = MaterialTheme.colorScheme.outline
  val spoken = pluralStringResource(R.plurals.pieces_verified, pieces.pieceCount, pieces.verified, pieces.pieceCount)
  Canvas(Modifier.fillMaxWidth().height(240.dp).semantics { contentDescription = spoken }) {
    val count = min(pieces.pieceCount, 1_200)
    // As large as they can be while all of them fit.
    var columns = 1
    while (ceil(count / columns.toFloat()) * (size.width / columns) > size.height) columns++
    val cell = size.width / columns
    val each = pieces.pieceCount.toDouble() / count
    val most = max(pieces.availability.maxOrNull() ?: 1, 1).toDouble()
    val gap = min(cell * 0.18f, 2.dp.toPx())
    for (index in 0 until count) {
      val start = (index * each).toInt()
      val end = min(max(((index + 1) * each).toInt(), start + 1), pieces.pieceCount)
      var owned = 0
      var coming = 0.0
      var available = 0.0
      for (piece in start until end) {
        if (piece / 8 < have.size && have[piece / 8].toInt() and (0x80 shr piece % 8) != 0) owned++
        coming += pieces.downloading[piece] ?: 0.0
        available += pieces.availability.getOrElse(piece) { 0 }
      }
      val share = owned.toDouble() / (end - start)
      val shade = when {
        share >= 1 -> color
        coming > 0 || share > 0 -> color.copy(alpha = (0.3 + 0.5 * max(share, coming / (end - start))).toFloat())
        else -> empty.copy(alpha = (0.12 + 0.2 * min(available / (end - start) / most, 1.0)).toFloat())
      }
      drawRoundRect(shade, Offset(index % columns * cell, index / columns * cell), Size(cell - gap, cell - gap), CornerRadius(cell * 0.22f))
    }
  }
}

@Composable
fun ActivitySection(details: Details) = SectionList {
  item {
    Column(Modifier.readable().clip(RoundedCornerShape(22.dp)).background(card).padding(16.dp), Arrangement.spacedBy(8.dp)) {
      SpeedChart(details.speedHistory)
    }
  }
  item {
    Group(Modifier.readable(), stringResource(R.string.events)) {
      details.events.forEach { event ->
        row {
          val status = LocalStatusColors.current
          Row(Modifier.padding(horizontal = 16.dp, vertical = 12.dp).semantics(mergeDescendants = true) {}, Arrangement.spacedBy(12.dp), Alignment.CenterVertically) {
            Icon(
              painterResource(if (event.kind == Event.Kind.info) R.drawable.ic_info else R.drawable.ic_warning), null, Modifier.size(20.dp),
              when (event.kind) {
                Event.Kind.info -> MaterialTheme.colorScheme.outline
                Event.Kind.warning -> status.warning
                Event.Kind.error -> status.error
              })
            Text(event.message, Modifier.weight(1f), style = MaterialTheme.typography.bodyMedium)
            Text(Format.time(event.date), color = MaterialTheme.colorScheme.onSurfaceVariant, style = MaterialTheme.typography.labelMedium)
          }
        }
      }
    }
  }
}

/** The last minutes of both speeds. A finger on it reads out a moment. */
@Composable
private fun SpeedChart(samples: List<SpeedSample>) {
  val status = LocalStatusColors.current
  val haptics = LocalHaptics.current
  var touched by remember { mutableStateOf<Float?>(null) }
  val most = samples.maxOfOrNull { max(it.download, it.upload) }?.coerceAtLeast(10_000.0) ?: 10_000.0
  val index = touched?.let { (it * (samples.size - 1)).roundToInt().coerceIn(0, max(samples.size - 1, 0)) }
  val shown = index?.let(samples::getOrNull) ?: samples.lastOrNull()
  val grid = MaterialTheme.colorScheme.outlineVariant
  val spoken = stringResource(R.string.speed_chart)
  Row(verticalAlignment = Alignment.CenterVertically) {
    Text(stringResource(R.string.speed), Modifier.weight(1f), style = MaterialTheme.typography.titleMedium)
    if (shown != null) {
      if (touched != null) Text(Format.time(shown.date), Modifier.padding(end = 12.dp), MaterialTheme.colorScheme.onSurfaceVariant, style = MaterialTheme.typography.labelMedium)
      Text("↓ ${Format.rate(shown.download, Format.zeroRate)}", color = status.download, style = MaterialTheme.typography.labelLarge)
      Text("  ↑ ${Format.rate(shown.upload, Format.zeroRate)}", color = status.upload, style = MaterialTheme.typography.labelLarge)
    }
  }
  val lineWidth = with(LocalDensity.current) { 2.5.dp.toPx() }
  Canvas(
    Modifier.fillMaxWidth().height(180.dp).semantics { contentDescription = spoken }.pointerInput(samples.size) {
      var last = -1
      awaitEachGesture {
        val down = awaitFirstDown()
        touched = down.position.x / size.width
        while (true) {
          val change = awaitPointerEvent().changes.firstOrNull { it.id == down.id }?.takeIf { it.pressed } ?: break
          touched = (change.position.x / size.width).coerceIn(0f, 1f)
          val now = (touched!! * 30).toInt()
          if (now != last) haptics.step()
          last = now
          change.consume()
        }
        touched = null
      }
    },
  ) {
    for (line in 0..3) drawLine(grid.copy(alpha = 0.6f), Offset(0f, size.height * line / 3f), Offset(size.width, size.height * line / 3f), 1.dp.toPx())
    if (samples.size < 2) return@Canvas
    fun path(value: (SpeedSample) -> Double) = Path().apply {
      samples.forEachIndexed { i, sample ->
        val x = size.width * i / (samples.size - 1)
        val y = size.height * (1 - (value(sample) / most / 1.08)).toFloat()
        if (i == 0) moveTo(x, y) else lineTo(x, y)
      }
    }
    val download = path { it.download }
    val area = Path().apply {
      addPath(download)
      lineTo(size.width, size.height)
      lineTo(0f, size.height)
      close()
    }
    drawPath(area, Brush.verticalGradient(listOf(status.download.copy(alpha = 0.32f), status.download.copy(alpha = 0.02f))))
    val stroke = Stroke(lineWidth, cap = StrokeCap.Round, join = StrokeJoin.Round)
    drawPath(path { it.upload }, status.upload, style = stroke)
    drawPath(download, status.download, style = stroke)
    if (index != null) {
      val x = size.width * index / (samples.size - 1)
      drawLine(grid, Offset(x, 0f), Offset(x, size.height), 1.5.dp.toPx())
      drawCircle(status.download, 5.dp.toPx(), Offset(x, size.height * (1 - (samples[index].download / most / 1.08)).toFloat()))
      drawCircle(status.upload, 5.dp.toPx(), Offset(x, size.height * (1 - (samples[index].upload / most / 1.08)).toFloat()))
    }
  }
}
