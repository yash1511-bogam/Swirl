package app.bitrig.swirl

import android.app.WallpaperManager
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import android.graphics.Path
import androidx.core.graphics.createBitmap
import kotlin.math.PI
import kotlin.math.sin

/**
 * The wallpaper of the pictures in Google Play: the paper from Scripts/store/Render.swift, so that Android takes its colours from it, and
 * the lock screen goes with the rest. Only for the emulator:
 * adb shell am broadcast -n app.bitrig.swirl/.StoreWallpaper --ei width 1280 --ei height 2856
 */
class StoreWallpaper : BroadcastReceiver() {
  private class Sheet(val color: Int, val place: Double, val height: Double, val start: Double)

  override fun onReceive(context: Context, intent: Intent) {
    val paper = paper(intent.getIntExtra("width", 1280), intent.getIntExtra("height", 2856))
    WallpaperManager.getInstance(context).setBitmap(paper)
  }

  private fun paper(width: Int, height: Int): Bitmap {
    val bitmap = createBitmap(width, height)
    val canvas = Canvas(bitmap)
    canvas.drawColor(Color.rgb(29, 25, 23))
    val top = 0.34
    SHEETS.forEach { sheet ->
      val path = Path()
      path.moveTo(-40f, height * 1.2f)
      for (x in -40..width + 40 step 8) {
        val turn = 2 * PI * x / width
        val wave = sin(turn / 2.7 + sheet.start) + 0.32 * sin(turn / 1.23 + sheet.start * 1.7)
        path.lineTo(x.toFloat(), (height * (top + (1 - top) * sheet.place + sheet.height * wave)).toFloat())
      }
      path.lineTo(width + 40f, height * 1.2f)
      path.close()
      val paint = Paint(Paint.ANTI_ALIAS_FLAG)
      paint.color = sheet.color
      paint.setShadowLayer(height * 0.0075f, 0f, -height * 0.0015f, Color.argb(87, 0, 0, 0))
      canvas.drawPath(path, paint)
    }
    return bitmap
  }

  private companion object {
    val SHEETS = listOf(
      Sheet(Color.rgb(48, 34, 27), 0.10, 0.050, 0.3),
      Sheet(Color.rgb(82, 38, 24), 0.34, 0.056, 2.2),
      Sheet(Color.rgb(149, 64, 35), 0.60, 0.048, 4.4),
      Sheet(Color.rgb(213, 133, 66), 0.835, 0.034, 0.9),
    )
  }
}
