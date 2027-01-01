package app.bitrig.swirl

import android.app.job.JobParameters
import app.bitrig.swirl.engine.MobileDataRule
import app.bitrig.swirl.engine.RunConditions
import app.bitrig.swirl.engine.Upload
import app.bitrig.swirl.engine.UploadList
import app.bitrig.swirl.engine.remote.OwnState
import app.bitrig.swirl.service.UploadRules
import app.bitrig.swirl.store.Swirl
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/** What the uploads job decides: when it runs, what it waits for, and when it ends or comes back. */
class UploadJobTest {
  private val moving = Upload("a", "Film.mkv", size = 1_000, sent = 400)
  private val retrying = Upload("b", "Clip.mp4", size = 500, sent = 100, problem = "Offline", problemKind = "waiting", nextTry = 1_900_000_000.0)
  private val stopped = Upload("c", "Notes.txt", size = 300, problem = "Full", problemKind = "storageFull")

  @Test fun onlyFromAndroid14() {
    assertFalse(UploadRules.usesJob(33))
    assertTrue(UploadRules.usesJob(34))
    assertTrue(UploadRules.usesJob(36))
  }

  @Test fun workIsWhatGoesOnByItself() {
    assertTrue(UploadRules.hasWork(UploadList(listOf(moving))))
    // Waiting to be tried again goes on by itself, so the job stays.
    assertTrue(UploadRules.hasWork(UploadList(listOf(retrying))))
    // One that waits for the person doesn't keep the job.
    assertFalse(UploadRules.hasWork(UploadList(listOf(stopped))))
    assertFalse(UploadRules.hasWork(UploadList()))
  }

  @Test fun remainingCountsWhatsLeftToSend() {
    assertEquals(600L + 400L, UploadRules.remaining(UploadList(listOf(moving, retrying, stopped))))
    // More sent than the size says never counts as less than nothing.
    assertEquals(0L, UploadRules.remaining(UploadList(listOf(moving.copy(sent = 5_000)))))
  }

  @Test fun waitsForWiFiOnlyWhenMobileDataIsOff() {
    assertFalse(UploadRules.needsUnmetered(RunConditions()))
    assertTrue(UploadRules.needsUnmetered(RunConditions(mobileData = MobileDataRule(MobileDataRule.Kind.never))))
    // A monthly limit is counted by the engine, which also counts the uploads.
    assertFalse(UploadRules.needsUnmetered(RunConditions(mobileData = MobileDataRule(MobileDataRule.Kind.limited, bytes = 1_000_000_000, resetDay = 1))))
  }

  @Test fun comesBackUnlessThePersonStoppedIt() {
    val list = UploadList(listOf(moving))
    assertTrue(UploadRules.comesBack(JobParameters.STOP_REASON_CONSTRAINT_CONNECTIVITY, list))
    assertTrue(UploadRules.comesBack(JobParameters.STOP_REASON_TIMEOUT, list))
    assertFalse(UploadRules.comesBack(JobParameters.STOP_REASON_USER, list))
    assertFalse(UploadRules.comesBack(JobParameters.STOP_REASON_CONSTRAINT_CONNECTIVITY, UploadList(listOf(stopped))))
  }

  /** The job and the copies of picked files go by this phone's own list, as EngineSwitch keeps the engine's text, whatever a server shows. */
  @Test fun thisPhonesOwnListDecides() {
    val own = OwnState(UploadList.serializer())
    val phone = """{"items":[{"id":"a","name":"Film.mkv","size":1000,"sent":400}],"finished":0,"done":[],"held":false}"""
    assertTrue(UploadRules.hasWork(own.read(phone) ?: UploadList()))
    // While the server that's shown has nothing on its way, this phone's copies stay as long as its own uploads need them.
    assertFalse(Swirl.copiesAreDone(own.read(phone), preparing = 0))
    assertTrue(Swirl.copiesAreDone(own.read("""{"items":[]}"""), preparing = 0))
    assertFalse(Swirl.copiesAreDone(own.read("""{"items":[]}"""), preparing = 1))
    // Before this phone's engine said what it has, nothing is known, so nothing goes.
    assertNull(own.read(null))
    assertFalse(Swirl.copiesAreDone(null, preparing = 0))
    // Damaged text is as good as nothing said.
    assertNull(own.read("""{"items":[{"id":"""))
    assertFalse(UploadRules.hasWork(own.read("""{"items":[{"id":""") ?: UploadList()))
  }
}
