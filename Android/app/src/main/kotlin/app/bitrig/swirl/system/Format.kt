package app.bitrig.swirl.system

import android.annotation.SuppressLint
import android.content.Context
import android.icu.text.CompactDecimalFormat
import android.icu.text.MeasureFormat
import android.icu.util.Measure
import android.icu.util.MeasureUnit
import android.text.format.DateUtils
import android.text.format.Formatter
import app.bitrig.swirl.R
import java.text.DateFormat
import java.text.NumberFormat
import java.util.Date
import java.util.Locale
import kotlin.math.max

/** Sizes, speeds and times in the person's language, the same everywhere in the app. */
@SuppressLint("StaticFieldLeak") // The application's context, in the app's language.
object Format {
  private lateinit var context: Context
  private val locale: Locale get() = context.resources.configuration.locales[0]

  fun use(context: Context) {
    this.context = Languages.wrap(context.applicationContext)
  }

  fun bytes(value: Long): String = Formatter.formatFileSize(context, max(value, 0))
  fun bytes(value: Double): String = bytes(value.toLong())

  /** A speed, or a dash when there is none. */
  fun rate(bytesPerSecond: Double, idle: String = "—"): String =
    if (bytesPerSecond < 1) idle else context.getString(R.string.per_second, bytes(bytesPerSecond))

  val zeroRate: String get() = context.getString(R.string.per_second, bytes(0L))

  /** For very little room, such as the status bar: "1.2M". */
  fun compactRate(bytesPerSecond: Double): String {
    var value = max(bytesPerSecond, 0.0)
    var unit = 0
    while (value >= 1000 && unit < 3) {
      value /= 1000
      unit++
    }
    val digits = if (value < 10 && unit > 0) 1 else 0
    return String.format(locale, "%.${digits}f", value) + "BKMG"[unit]
  }

  fun percent(fraction: Double, precise: Boolean = false): String {
    val value = fraction.coerceIn(0.0, 1.0)
    return NumberFormat.getPercentInstance(locale).apply {
      val digits = if (precise && value < 1) 1 else 0
      minimumFractionDigits = digits
      maximumFractionDigits = digits
      roundingMode = java.math.RoundingMode.DOWN
    }.format(value)
  }

  fun ratio(value: Double): String = NumberFormat.getNumberInstance(locale).apply { minimumFractionDigits = 2; maximumFractionDigits = 2 }.format(value)
  fun number(value: Number): String = NumberFormat.getNumberInstance(locale).format(value)
  fun compact(value: Int): String = CompactDecimalFormat.getInstance(locale, CompactDecimalFormat.CompactStyle.SHORT).format(value.toLong())

  fun eta(seconds: Double?): String {
    if (seconds == null || !seconds.isFinite() || seconds <= 0) return "—"
    if (seconds > 60 * 60 * 24 * 30) return "∞"
    val total = max(seconds.toLong(), 1)
    val parts = listOf(MeasureUnit.DAY to total / 86_400, MeasureUnit.HOUR to total / 3_600 % 24, MeasureUnit.MINUTE to total / 60 % 60, MeasureUnit.SECOND to total % 60)
    val shown = parts.dropWhile { it.second == 0L }.take(2).filter { it.second > 0 }.map { Measure(it.second, it.first) }
    return MeasureFormat.getInstance(locale, MeasureFormat.FormatWidth.NARROW).formatMeasures(*shown.toTypedArray())
  }

  /** "10:35" or "1:02:10". */
  fun duration(seconds: Double): String = DateUtils.formatElapsedTime(seconds.toLong()).removePrefix("0")

  fun ago(date: Double): String =
    DateUtils.getRelativeTimeSpanString((date * 1000).toLong(), System.currentTimeMillis(), DateUtils.MINUTE_IN_MILLIS, DateUtils.FORMAT_ABBREV_RELATIVE).toString()

  fun day(date: Double): String = DateFormat.getDateInstance(DateFormat.MEDIUM, locale).format(Date((date * 1000).toLong()))
  fun moment(date: Double): String = DateFormat.getDateTimeInstance(DateFormat.MEDIUM, DateFormat.SHORT, locale).format(Date((date * 1000).toLong()))
  fun time(date: Double): String = DateFormat.getTimeInstance(DateFormat.MEDIUM, locale).format(Date((date * 1000).toLong()))
}
