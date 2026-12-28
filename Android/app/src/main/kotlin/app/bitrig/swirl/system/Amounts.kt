package app.bitrig.swirl.system

import kotlin.math.floor
import kotlin.math.pow
import kotlin.math.roundToLong

/** The units sizes are told in, each a thousand times the one before, and how exact a number in it is: the way the iPhone and the Mac write them. */
enum class SizeUnit(val digits: Int) { Byte(0), Kilobyte(0), Megabyte(1), Gigabyte(2), Terabyte(2), Petabyte(2) }

/** A size as it's written: 18.4 and megabytes, 851 and kilobytes. */
data class Amount(val number: Double, val unit: SizeUnit) {
  companion object {
    fun of(bytes: Long): Amount {
      var unit = SizeUnit.Byte
      var number = bytes.coerceAtLeast(0).toDouble()
      while (rounded(number, unit) >= 1000 && unit != SizeUnit.Petabyte) {
        number /= 1000
        unit = SizeUnit.entries[unit.ordinal + 1]
      }
      return Amount(rounded(number, unit), unit)
    }

    private fun rounded(number: Double, unit: SizeUnit): Double {
      val steps = 10.0.pow(unit.digits)
      val scaled = number * steps
      return (if (scaled < 1e15) scaled.roundToLong().toDouble() else floor(scaled)) / steps
    }
  }
}

private val unitAfterNumber = Regex("(\\d) (?=\\p{L}|%)")

/** A number stays on the line of its unit, and a dash on that of the words before it. */
fun String.keepingUnits(): String = replace(unitAfterNumber, "$1\u00A0").replace(" –", "\u00A0–")
