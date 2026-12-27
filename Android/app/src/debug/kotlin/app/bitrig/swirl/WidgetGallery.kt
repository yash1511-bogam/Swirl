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
import app.bitrig.swirl.widget.SlowWidgetReceiver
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
      // For Google Play: all of them, below each other on a phone and in two columns on a tablet.
      else -> {
        val first = listOf(listOf(376 to 330), listOf(280 to 110, 80 to 110))
        val second = listOf(listOf(376 to 200), listOf(376 to 240))
        if (resources.configuration.smallestScreenWidthDp < 600) {
          column.fill(*first.toTypedArray(), second[0])
        } else {
          val columns = LinearLayout(this).apply { gravity = Gravity.CENTER }
          column.addView(columns)
          listOf(first, second).forEach { rows ->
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

  private fun dp(value: Int) = (value * resources.displayMetrics.density).toInt()

  private fun LinearLayout.addView(view: android.view.View, size: Pair<Int, Int>) =
    addView(view, LinearLayout.LayoutParams(size.first, size.second).apply { setMargins(dp(8), dp(8), dp(8), dp(8)) })

  private fun widget(width: Int, height: Int): android.view.View {
    val manager = AppWidgetManager.getInstance(this)
    val id = host.allocateAppWidgetId()
    val provider = ComponentName(this, if (width < 100) SlowWidgetReceiver::class.java else TransfersWidgetReceiver::class.java)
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
