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
    val sizes = if (page == 0) listOf(listOf(170 to 110, 80 to 90), listOf(170 to 160), listOf(360 to 110), listOf(360 to 200)) else listOf(listOf(360 to 250), listOf(360 to 330))
    host.deleteHost()
    host.startListening()
    sizes.forEach { line ->
      val row = LinearLayout(this)
      column.addView(row)
      line.forEach { (width, height) -> row.addView(widget(width, height), dp(width) to dp(height)) }
    }
    MainScope().launch { Widgets.refresh(applicationContext) }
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
