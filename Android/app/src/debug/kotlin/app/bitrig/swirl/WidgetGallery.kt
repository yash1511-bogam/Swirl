package app.bitrig.swirl

import android.app.Activity
import android.appwidget.AppWidgetHost
import android.appwidget.AppWidgetManager
import android.content.ComponentName
import android.os.Build
import android.os.Bundle
import android.util.SizeF
import android.view.Gravity
import android.widget.FrameLayout
import android.widget.LinearLayout
import app.bitrig.swirl.widget.RemainingWidgetReceiver
import app.bitrig.swirl.widget.SlowWidgetReceiver
import app.bitrig.swirl.widget.SpeedsWidgetReceiver
import app.bitrig.swirl.widget.TransfersWidgetReceiver
import app.bitrig.swirl.widget.Widgets
import kotlinx.coroutines.MainScope
import kotlinx.coroutines.launch

/**
 * The real widgets in the sizes a home screen gives them, to look at them all at once. Before the first time:
 * adb shell appwidget grantbind --package app.bitrig.swirl
 */
class WidgetGallery : Activity() {
  private val host by lazy { AppWidgetHost(this, 1) }

  override fun onCreate(savedInstanceState: Bundle?) {
    super.onCreate(savedInstanceState)
    val page = intent.getIntExtra("page", 0)
    val column = LinearLayout(this).apply {
      orientation = LinearLayout.VERTICAL
      gravity = Gravity.CENTER
    }
    setContentView(column)
    host.deleteHost()
    host.startListening()
    when (page) {
      0 -> column.fill(listOf(170 to 110, 80 to 90), listOf(170 to 160), listOf(360 to 110), listOf(360 to 200))
      1 -> column.fill(listOf(360 to 250), listOf(360 to 330))
      3 -> column.fill(listOf(SpeedsWidgetReceiver::class.java, RemainingWidgetReceiver::class.java))
      // For Google Play: all of them once, below each other on a phone and in two columns on a tablet, which they fill as far as it goes.
      else -> {
        val room = resources.configuration.smallestScreenWidthDp
        if (room < 600) column.fill(listOf(376 to 330), listOf(240 to 144, 120 to 144), listOf(376 to 200))
        else {
          val columns = LinearLayout(this).apply { gravity = Gravity.CENTER }
          column.addView(columns)
          val halves =
            if (room < 800) listOf(listOf(listOf(470 to 354), listOf(354 to 150, 100 to 150)), listOf(listOf(470 to 200), listOf(470 to 304)))
            else listOf(listOf(listOf(600 to 440), listOf(420 to 176, 164 to 176)), listOf(listOf(600 to 210), listOf(600 to 110), listOf(600 to 280)))
          halves.forEach { rows ->
            val half = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL }
            columns.addView(half)
            half.fill(*rows.toTypedArray())
          }
        }
      }
    }
    MainScope().launch { Widgets.refresh(applicationContext) }
  }

  private fun LinearLayout.fill(vararg rows: List<Pair<Int, Int>>) = rows.forEach { line ->
    val row = LinearLayout(context).apply { gravity = Gravity.CENTER }
    addView(row)
    line.forEach { (width, height) -> row.addView(widget(width, height), dp(width) to dp(height)) }
  }

  /** The two small ones about one thing each, as large as two by two cells. */
  private fun LinearLayout.fill(receivers: List<Class<*>>) {
    val row = LinearLayout(context).apply { gravity = Gravity.CENTER }
    addView(row)
    receivers.forEach { row.addView(widget(160, 150, it), dp(160) to dp(150)) }
  }

  private fun dp(value: Int) = (value * resources.displayMetrics.density).toInt()

  private fun LinearLayout.addView(view: android.view.View, size: Pair<Int, Int>) =
    addView(view, LinearLayout.LayoutParams(size.first, size.second).apply { setMargins(dp(8), dp(8), dp(8), dp(8)) })

  private fun widget(width: Int, height: Int, receiver: Class<*> = if (width < 170) SlowWidgetReceiver::class.java else TransfersWidgetReceiver::class.java): android.view.View {
    val manager = AppWidgetManager.getInstance(this)
    val id = host.allocateAppWidgetId()
    val provider = ComponentName(this, receiver)
    if (!manager.bindAppWidgetIdIfAllowed(id, provider)) return FrameLayout(this)
    return host.createView(applicationContext, id, manager.getAppWidgetInfo(id)).apply {
      setPadding(0, 0, 0, 0)
      if (Build.VERSION.SDK_INT >= 31) updateAppWidgetSize(Bundle(), listOf(SizeF(width.toFloat(), height.toFloat())))
    }
  }

  override fun onDestroy() {
    host.stopListening()
    super.onDestroy()
  }
}
