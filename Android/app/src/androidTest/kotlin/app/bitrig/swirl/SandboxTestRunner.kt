package app.bitrig.swirl

import android.app.Activity
import android.app.Instrumentation
import android.os.Bundle
import org.junit.runner.Description
import org.junit.runner.JUnitCore
import org.junit.runner.Request
import org.junit.runner.notification.Failure
import org.junit.runner.notification.RunListener

/**
 * Runs the instrumented tests with JUnit, and reports each the way Android's test tools read it, so that
 * `./gradlew :app:connectedDebugAndroidTest` lists them. AndroidX's runner does the same, but it isn't among the
 * dependencies whose checksums are known (gradle/verification-metadata.xml), and JUnit is.
 */
class SandboxTestRunner : Instrumentation() {
  override fun onCreate(arguments: Bundle?) {
    super.onCreate(arguments)
    current = this
    given = arguments ?: Bundle()
    start()
  }

  override fun onStart() {
    super.onStart()
    val core = JUnitCore()
    // `-e swirl.only BlocklistLoadTest` runs one class, as `swirl-bench android --blocklist` does.
    val tests = given.getString("swirl.only")?.let { only -> TESTS.filter { it.simpleName == only } } ?: TESTS
    val reporter = Reporter(this, tests.sumOf { Request.aClass(it).runner.testCount() })
    core.addListener(reporter)
    val result = core.run(*tests.toTypedArray())
    val summary = "\nTests: ${result.runCount}, failed: ${result.failureCount}, skipped: ${result.ignoreCount + reporter.assumptions}\n"
    finish(Activity.RESULT_OK, Bundle().apply { putString(REPORT_KEY_STREAMRESULT, summary) })
  }

  /** The status codes and keys of Android's InstrumentationResultParser. */
  private class Reporter(private val instrumentation: Instrumentation, private val total: Int) : RunListener() {
    private var number = 0
    private var code = OK
    private var stack: String? = null
    var assumptions = 0
      private set

    private fun report(code: Int, description: Description, stack: String? = null) {
      val values = Bundle().apply {
        putString("id", "AndroidJUnitRunner")
        putString("class", description.className)
        putString("test", description.methodName ?: "initializationError")
        putInt("numtests", total)
        putInt("current", number)
        if (stack != null) {
          putString("stack", stack)
          putString(Instrumentation.REPORT_KEY_STREAMRESULT, "\n$stack")
        }
      }
      instrumentation.sendStatus(code, values)
    }

    override fun testStarted(description: Description) {
      number++
      code = OK
      stack = null
      report(START, description)
    }

    override fun testFailure(failure: Failure) {
      // A whole class that couldn't run never started a test.
      if (failure.description.methodName == null) {
        number++
        report(START, failure.description)
        report(FAILURE, failure.description, failure.trace)
        return
      }
      code = FAILURE
      stack = failure.trace
    }

    override fun testAssumptionFailure(failure: Failure) {
      code = ASSUMPTION_FAILURE
      stack = failure.trace
      assumptions++
    }

    override fun testIgnored(description: Description) {
      number++
      report(START, description)
      report(IGNORED, description)
    }

    override fun testFinished(description: Description) = report(code, description, stack)
  }

  companion object {
    private val TESTS = listOf(MediaSandboxTest::class.java, PowerSavingTest::class.java, FoldingTest::class.java, BlocklistLoadTest::class.java)
    private const val START = 1
    private const val OK = 0
    private const val FAILURE = -2
    private const val IGNORED = -3
    private const val ASSUMPTION_FAILURE = -4

    /** The running instrumentation, for the tests: they get the app's context from it. */
    lateinit var current: Instrumentation
      private set

    /** What the run was given with `-e name value`, such as the link that the tests on real devices transfer (DeviceTools.kt). */
    var given: Bundle = Bundle()
      private set
  }
}
