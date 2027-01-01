package app.bitrig.swirl

import app.bitrig.swirl.system.CrashReports
import java.io.FileNotFoundException
import java.io.IOException
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertSame
import org.junit.Assert.assertTrue
import org.junit.Test

/** A crash report keeps the kinds of error and the lines they came from, and loses everything they said. */
class CrashReportsTest {
  /** Has no constructor without words, as many of the app's own errors. */
  private class Refused(address: String) : Exception("Refused by $address")

  private val secrets = listOf("Holiday Film", "/storage/emulated/0/Download", "tracker.example", "passkey", "hunter2", "192.0.2.7")

  private fun assertQuiet(report: String) = secrets.forEach { assertFalse("The report says $it:\n$report", report.contains(it)) }

  @Test fun theKindsAndLinesStayAndTheWordsGo() {
    val cause = IOException("https://tracker.example/announce?passkey=hunter2 from 192.0.2.7")
    val problem = IllegalStateException("Couldn't open /storage/emulated/0/Download/Holiday Film.mkv", cause)
    val quiet = CrashReports.scrubbed(problem)
    assertSame(IllegalStateException::class.java, quiet.javaClass)
    assertNull(quiet.message)
    assertEquals(problem.stackTrace.toList(), quiet.stackTrace.toList())
    assertSame(IOException::class.java, quiet.cause?.javaClass)
    assertEquals(cause.stackTrace.toList(), quiet.cause?.stackTrace?.toList())
    val report = quiet.stackTraceToString()
    assertQuiet(report)
    assertTrue(report, report.startsWith("java.lang.IllegalStateException\n"))
    assertTrue(report, report.contains("Caused by: java.io.IOException\n"))
    assertTrue(report, report.contains("CrashReportsTest.theKindsAndLinesStayAndTheWordsGo"))
  }

  /** An error that can't be made without its message still shows its own class, and nothing it said. */
  @Test fun anErrorThatAlwaysSaysSomethingIsNamedOnly() {
    val problem = Refused("192.0.2.7 for Holiday Film")
    problem.addSuppressed(FileNotFoundException("/storage/emulated/0/Download/Holiday Film.part"))
    val quiet = CrashReports.scrubbed(problem)
    val report = quiet.stackTraceToString()
    assertQuiet(report)
    assertEquals(Refused::class.java.name, quiet.toString())
    assertEquals(1, quiet.suppressed.size)
    assertSame(FileNotFoundException::class.java, quiet.suppressed[0].javaClass)
    assertTrue(report, report.contains("Suppressed: java.io.FileNotFoundException\n"))
  }

  /** Causes that point back at each other end, and so does a very long chain. */
  @Test fun circlesAndLongChainsEnd() {
    val first = IOException()
    val second = IllegalArgumentException("passkey=hunter2", first)
    first.initCause(second)
    val report = CrashReports.scrubbed(first).stackTraceToString()
    assertQuiet(report)
    var long: Throwable = IOException("tracker.example")
    repeat(1_000) { long = IllegalStateException("Holiday Film", long) }
    val chain = generateSequence(CrashReports.scrubbed(long)) { it.cause }.count()
    assertTrue("$chain", chain in 2..20)
  }
}
