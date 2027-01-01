package app.bitrig.swirl

import android.os.Bundle
import android.os.SystemClock
import android.util.Log
import app.bitrig.swirl.system.attempt
import java.io.File
import java.util.Locale
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.intOrNull
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * How long a blocklist of a million ranges takes to load on this device, through the same bridge method as "Import
 * List" on the Privacy page: the engine reads the list, merges its ranges, writes its table and opens it. The roadmap wants
 * it within two seconds on a phone. The time goes into the run's output as `swirl.blocklist.loadSeconds`, which
 * `swirl-bench android --blocklist` reads, and into the log. It needs no seed nearby, so it runs on every device.
 */
class BlocklistLoadTest {
  @Test
  fun aMillionRangesLoadWithinTwoSeconds() {
    Device.launch()
    val file = File(Device.context.cacheDir, "swirl-million.p2p")
    file.bufferedWriter().use { out ->
      for (index in 0 until RANGES) {
        val start = index.toLong() shl 12
        val first = "${start shr 24}.${(start shr 16) and 0xFF}.${(start shr 8) and 0xFF}"
        out.write("Range $index:$first.0-$first.255\n")
      }
    }
    var id: String? = null
    try {
      val started = SystemClock.elapsedRealtimeNanos()
      val answer = Device.call("blocklist.import", "path" to file.path, "name" to "Benchmark").jsonObject
      val seconds = (SystemClock.elapsedRealtimeNanos() - started) / 1e9
      id = answer["id"]?.jsonPrimitive?.contentOrNull
      Log.i(TAG, "A blocklist of $RANGES ranges loaded in ${String.format(Locale.ROOT, "%.3f", seconds)} s")
      // Status 2 is a test's progress to Android's tools: shown with the results, and counted as nothing.
      Device.instrumentation.sendStatus(2, Bundle().apply { putString("swirl.blocklist.loadSeconds", seconds.toString()) })
      assertEquals(RANGES, answer["entries"]?.jsonPrimitive?.intOrNull)
      assertTrue("A million ranges took ${String.format(Locale.ROOT, "%.2f", seconds)} s, more than $LIMIT_SECONDS", seconds <= LIMIT_SECONDS)
    } finally {
      // The list was only for the measurement: the app's settings are as they were.
      id?.let { attempt { Device.call("blocklist.remove", "id" to it) } }
      file.delete()
    }
  }

  private companion object {
    const val TAG = "SwirlBlocklist"
    const val RANGES = 1_000_000
    const val LIMIT_SECONDS = 2.0
  }
}
