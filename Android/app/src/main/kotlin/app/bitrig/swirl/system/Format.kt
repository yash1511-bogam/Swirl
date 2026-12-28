package app.bitrig.swirl.system

import android.app.Application
import android.content.Context
import android.content.res.Resources
import android.icu.text.CompactDecimalFormat
import android.icu.text.DisplayContext
import android.icu.text.MeasureFormat
import android.icu.text.RelativeDateTimeFormatter
import android.icu.util.Measure
import android.icu.util.MeasureUnit
import android.icu.util.ULocale
import android.os.Build
import android.text.format.DateUtils
import app.bitrig.swirl.R
import java.text.DateFormat
import java.text.NumberFormat
import java.util.Date
import java.util.Locale
import kotlin.math.abs
import kotlin.math.floor
import kotlin.math.max

/** Sizes, speeds and times in the person's language, the same everywhere in the app. */
object Format {
  private lateinit var app: Application
  private lateinit var words: Resources
  private val locale: Locale get() = words.configuration.locales[0]
  /** In the app's own language, which Android itself takes care of from version 13. */
  private val context: Context get() = if (Build.VERSION.SDK_INT >= 33) app else app.createConfigurationContext(words.configuration)

  fun use(context: Context) {
    app = context.applicationContext as Application
    words = Languages.wrap(app).resources
  }

  /** "18.4 MB", as the iPhone and the Mac write it. The number and its unit stay on one line. */
  fun bytes(value: Long): String {
    val amount = Amount.of(value)
    return bytes(amount.number, amount.unit)
  }

  private fun bytes(number: Double, unit: SizeUnit): String {
    // Android 10 has no word for them.
    val amount = if (unit == SizeUnit.Petabyte && Build.VERSION.SDK_INT < 30) number * 1000 else number
    val measure = when (unit) {
      SizeUnit.Byte -> MeasureUnit.BYTE
      SizeUnit.Kilobyte -> MeasureUnit.KILOBYTE
      SizeUnit.Megabyte -> MeasureUnit.MEGABYTE
      SizeUnit.Gigabyte -> MeasureUnit.GIGABYTE
      SizeUnit.Terabyte -> MeasureUnit.TERABYTE
      SizeUnit.Petabyte -> if (Build.VERSION.SDK_INT >= 30) MeasureUnit.PETABYTE else MeasureUnit.TERABYTE
    }
    val numbers = android.icu.text.NumberFormat.getInstance(locale).apply { maximumFractionDigits = unit.digits }
    val width = if (unit == SizeUnit.Byte) MeasureFormat.FormatWidth.WIDE else MeasureFormat.FormatWidth.SHORT
    return MeasureFormat.getInstance(locale, width, numbers).formatMeasures(Measure(amount, measure)).replace(' ', '\u00A0')
  }
  fun bytes(value: Double): String = bytes(value.toLong())

  /** A speed, or a dash when there is none. */
  fun rate(bytesPerSecond: Double, idle: String = "—"): String =
    if (bytesPerSecond < 1) idle else words.getString(R.string.per_second, bytes(bytesPerSecond))

  val zeroRate: String get() = words.getString(R.string.per_second, bytes(0.0, SizeUnit.Kilobyte))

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

  /** @param units How exact it is: "1h 12m", or only "1h". */
  fun eta(seconds: Double?, units: Int = 2): String {
    if (seconds == null || !seconds.isFinite() || seconds <= 0) return "—"
    if (seconds > 60 * 60 * 24 * 30) return "∞"
    val total = max(seconds.toLong(), 1)
    val parts = listOf(MeasureUnit.DAY to total / 86_400, MeasureUnit.HOUR to total / 3_600 % 24, MeasureUnit.MINUTE to total / 60 % 60, MeasureUnit.SECOND to total % 60)
    val shown = parts.dropWhile { it.second == 0L }.take(units).filter { it.second > 0 }.map { Measure(it.second, it.first) }
    return MeasureFormat.getInstance(locale, MeasureFormat.FormatWidth.NARROW).formatMeasures(*shown.toTypedArray())
  }

  /** "10:35" or "1:02:10". */
  fun duration(seconds: Double): String = DateUtils.formatElapsedTime(seconds.toLong()).removePrefix("0")

  fun ago(date: Double): String =
    ago(date, DisplayContext.CAPITALIZATION_FOR_STANDALONE)

  /** The same for the middle of a sentence: "next in 23 min." */
  fun agoInside(date: Double): String = ago(date, DisplayContext.CAPITALIZATION_FOR_MIDDLE_OF_SENTENCE)

  private fun ago(date: Double, place: DisplayContext): String {
    val words = RelativeDateTimeFormatter.getInstance(ULocale.forLocale(locale), null, RelativeDateTimeFormatter.Style.SHORT, place)
    val minutes = (date - System.currentTimeMillis() / 1000.0) / 60
    val direction = if (minutes < 0) RelativeDateTimeFormatter.Direction.LAST else RelativeDateTimeFormatter.Direction.NEXT
    val away = abs(minutes)
    return when {
      away < 1 -> words.format(RelativeDateTimeFormatter.Direction.PLAIN, RelativeDateTimeFormatter.AbsoluteUnit.NOW)
      away < 60 -> words.format(floor(away), direction, RelativeDateTimeFormatter.RelativeUnit.MINUTES)
      away < 60 * 24 -> words.format(floor(away / 60), direction, RelativeDateTimeFormatter.RelativeUnit.HOURS)
      else -> words.format(floor(away / 60 / 24), direction, RelativeDateTimeFormatter.RelativeUnit.DAYS)
    }
  }

  fun day(date: Double): String = DateFormat.getDateInstance(DateFormat.MEDIUM, locale).format(Date((date * 1000).toLong()))
  fun moment(date: Double): String = DateFormat.getDateTimeInstance(DateFormat.MEDIUM, DateFormat.SHORT, locale).format(Date((date * 1000).toLong()))
  fun time(date: Double): String = DateFormat.getTimeInstance(DateFormat.MEDIUM, locale).format(Date((date * 1000).toLong()))
}
