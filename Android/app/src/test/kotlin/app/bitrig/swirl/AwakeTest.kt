package app.bitrig.swirl

import app.bitrig.swirl.engine.EngineClient
import app.bitrig.swirl.engine.WorkState
import app.bitrig.swirl.service.Awake
import app.bitrig.swirl.service.PowerState
import app.bitrig.swirl.store.EngineSettings
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/** When the processor and Wi-Fi stay awake: the same as `KeepAwake` decides it on the other devices. */
class AwakeTest {
  private val moving = WorkState(listOf("download"))
  private val seeding = WorkState(isSeeding = true)
  private val idle = WorkState()
  /** Plugged in, however empty the battery is. */
  private val plugged = PowerState(isOnBattery = false, batteryLevel = 5)

  private fun battery(level: Int?) = PowerState(isOnBattery = true, batteryLevel = level)

  @Test fun onlyWhileDataMovesAsStandard() {
    assertTrue(Awake.holds(moving, Awake.TRANSFERRING, plugged, 20))
    assertTrue(Awake.holds(WorkState(listOf("cloud"), isSeeding = true), Awake.TRANSFERRING, plugged, 20))
    assertFalse(Awake.holds(seeding, Awake.TRANSFERRING, plugged, 20))
    assertFalse(Awake.holds(idle, Awake.TRANSFERRING, plugged, 20))
  }

  @Test fun workOnFilesCountsLikeData() {
    // Folders kept in step, unpacking, moves and batches, as the engine says them, and kinds that a newer engine knows.
    for (kind in listOf("sync", "unpack", "move", "batch", "somethingNew")) {
      assertTrue(Awake.holds(WorkState(listOf(kind)), Awake.TRANSFERRING, plugged, 20))
      // The transfer service's own state doesn't show them, so they keep it by themselves.
      assertTrue(WorkState(listOf("cloud", kind)).isWorkingBeyondTransfers)
    }
    // What it shows, it decides about itself: uploads and web downloads may go on in jobs of their own.
    assertFalse(WorkState(listOf("download", "upload", "check", "media", "cloud", "web")).isWorkingBeyondTransfers)
    assertFalse(idle.isWorkingBeyondTransfers)
  }

  @Test fun alsoWhileSeeding() {
    assertTrue(Awake.holds(seeding, Awake.SEEDING, plugged, 20))
    assertTrue(Awake.holds(moving, Awake.SEEDING, plugged, 20))
    assertFalse(Awake.holds(idle, Awake.SEEDING, plugged, 20))
    assertFalse(Awake.holds(seeding, Awake.SEEDING, battery(15), 20))
  }

  @Test fun neverMeansNever() {
    val everything = WorkState(listOf("download", "upload", "check", "media", "cloud", "web", "sync", "unpack", "move", "batch"), isSeeding = true)
    for (work in listOf(moving, seeding, everything)) {
      for (power in listOf(PowerState(hasBattery = false), plugged, battery(100))) assertFalse(Awake.holds(work, Awake.NEVER, power, 0))
    }
  }

  @Test fun onBatteryOnlyAboveTheLevel() {
    assertTrue(Awake.holds(moving, Awake.TRANSFERRING, battery(21), 20))
    assertFalse(Awake.holds(moving, Awake.TRANSFERRING, battery(20), 20))
    assertFalse(Awake.holds(moving, Awake.TRANSFERRING, battery(3), 20))
    assertTrue(Awake.holds(moving, Awake.TRANSFERRING, battery(1), 0))
    assertFalse(Awake.holds(moving, Awake.TRANSFERRING, battery(100), 100))
    assertTrue(Awake.holds(moving, Awake.TRANSFERRING, plugged, 100))
  }

  @Test fun aBatteryThatDoesNotSayHowFullItIs() {
    assertFalse(Awake.holds(moving, Awake.TRANSFERRING, battery(null), 20))
    assertTrue(Awake.holds(moving, Awake.TRANSFERRING, battery(null), 0))
  }

  @Test fun aChoiceOfANewerEngineCountsAsTheStandardOne() {
    assertTrue(Awake.holds(moving, "sometimes", plugged, 20))
    assertFalse(Awake.holds(seeding, "sometimes", plugged, 20))
  }

  @Test fun theBatteryAsAndroidSaysIt() {
    assertEquals(PowerState(hasBattery = true, isOnBattery = true, batteryLevel = 42), PowerState.of(plugged = 0, level = 42, scale = 100))
    assertEquals(PowerState(hasBattery = true, isOnBattery = false, batteryLevel = 50), PowerState.of(plugged = 2, level = 128, scale = 256))
    assertNull(PowerState.of(plugged = 0, level = -1, scale = 100).batteryLevel)
    assertNull(PowerState.of(plugged = 0, level = 50, scale = 0).batteryLevel)
    assertEquals(100, PowerState.of(plugged = 0, level = 300, scale = 100).batteryLevel)
    // A device without a battery never runs on one.
    assertFalse(PowerState.of(plugged = 0, level = 0, scale = 0, isPresent = false).isOnBattery)
  }

  @Test fun theEnginesWordsAreRead() {
    val work = EngineClient.json.decodeFromString(WorkState.serializer(), """{"moving":["download","cloud"],"isSeeding":true}""")
    assertEquals(listOf("download", "cloud"), work.moving)
    assertTrue(work.isMoving)
    assertTrue(work.isSeeding)
    // An engine that doesn't say anything about it moves nothing.
    assertFalse(EngineClient.json.decodeFromString(WorkState.serializer(), "{}").isMoving)
  }

  @Test fun anOddLevelShowsAsTheNearestChoice() {
    assertEquals(20, Awake.batteryLevel(23))
    assertEquals(100, Awake.batteryLevel(80))
    assertEquals(0, Awake.batteryLevel(-5))
  }

  @Test fun theSameChoicesAsOnTheOtherDevices() {
    assertEquals(listOf("transferring", "seeding", "never"), Awake.choices)
    assertEquals(listOf(0, 10, 20, 50, 100), Awake.batteryLevels)
    assertEquals(Awake.STANDARD_BATTERY_LEVEL, EngineSettings().keepAwakeBatteryLevel)
    assertEquals(Awake.TRANSFERRING, EngineSettings().keepAwake)
  }
}
