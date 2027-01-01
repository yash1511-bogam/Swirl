package app.bitrig.swirl

import android.os.Build
import android.os.PowerManager
import app.bitrig.swirl.ui.settings.deviceLine
import org.junit.After
import org.junit.Assert.assertTrue
import org.junit.Assume.assumeTrue
import org.junit.Before
import org.junit.Test

/**
 * A real transfer while Android saves power: Doze, battery saver, and the app's standby bucket at its strictest. Each
 * may slow it down or hold it, but nothing that arrived is lost, and it goes on by itself once the device stops saving.
 * Makers' own power saving can't be switched from a test, so the diagnostics report names the maker and whether Swirl is
 * exempt from battery optimization, which is what to look at when a phone stops it anyway.
 *
 * Needs a phone or tablet, and `-e swirl.link <magnet link>` of a torrent that a computer on the same network seeds:
 * `./gradlew :app:connectedDebugAndroidTest -Pandroid.testInstrumentationRunnerArguments.swirl.link='magnet:?…'`.
 */
class PowerSavingTest {
  private var id: String? = null
  private val packageName get() = Device.context.packageName

  @Before
  fun setUp() {
    assumeTrue("Needs -e swirl.link with the magnet link of a torrent that a computer on this network seeds", Device.link != null)
    Device.launch()
    val added = Device.addLink()
    id = added
    assertTrue("The transfer never got anything", Device.waitUntil(180) { Device.downloaded(added) > 0 || Device.isComplete(added) })
  }

  @After
  fun tearDown() {
    Device.shell("dumpsys deviceidle unforce")
    Device.shell("dumpsys battery reset")
    Device.shell("cmd power set-mode 0")
    Device.shell("am set-standby-bucket $packageName active")
    id?.let { Device.remove(it) }
  }

  /** What arrived stays, and once the device wakes up it goes on within a few minutes. */
  private fun goesOnAfter(id: String, saving: () -> Unit, stop: () -> Unit) {
    val before = Device.downloaded(id)
    saving()
    Thread.sleep(120_000)
    val during = Device.downloaded(id)
    assertTrue("Saving power lost what had arrived: $before, then $during", during >= before)
    stop()
    assertTrue("It doesn't go on afterwards", Device.waitUntil(240) { Device.isComplete(id) || Device.downloaded(id) > during })
  }

  @Test
  fun dozeLosesNothingAndItGoesOn() {
    val transfer = id ?: return
    goesOnAfter(transfer, {
      Device.shell("dumpsys battery unplug")
      Device.shell("dumpsys deviceidle force-idle")
    }) {
      Device.shell("dumpsys deviceidle unforce")
      Device.shell("dumpsys battery reset")
    }
  }

  @Test
  fun batterySaverLosesNothingAndItGoesOn() {
    val transfer = id ?: return
    goesOnAfter(transfer, { Device.shell("cmd power set-mode 1") }) { Device.shell("cmd power set-mode 0") }
  }

  @Test
  fun theStrictestStandbyBucketLosesNothingAndItGoesOn() {
    val transfer = id ?: return
    goesOnAfter(transfer, { Device.shell("am set-standby-bucket $packageName restricted") }) { Device.shell("am set-standby-bucket $packageName active") }
  }

  @Test
  fun theReportSaysWhatMattersForMakersPowerSaving() {
    val line = deviceLine(Device.context)
    assertTrue(line.contains(Build.MANUFACTURER))
    val power = Device.context.getSystemService(PowerManager::class.java)
    val exempt = power?.isIgnoringBatteryOptimizations(packageName) == true
    assertTrue(line.contains(if (exempt) "battery not optimized" else "battery optimized"))
  }
}
