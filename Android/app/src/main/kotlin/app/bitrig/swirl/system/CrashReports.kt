package app.bitrig.swirl.system

import android.os.Process
import java.util.IdentityHashMap
import kotlin.system.exitProcess

/**
 * What Android writes down when Swirl crashes, in its log and in the reports a store collects, has no names, addresses, links or
 * passwords. A crash is reported as before, with the same kinds of error and the same lines of code, but without what the errors
 * say, which can be a file, a server or what someone downloads.
 */
object CrashReports {
  /** Causes and suppressed errors deeper than this are left out. They can even point back at each other. */
  private const val DEPTH = 8

  /** Has to come first, before anything can crash. */
  fun install() {
    val system = Thread.getDefaultUncaughtExceptionHandler()
    if (system is Scrubbing) return
    Thread.setDefaultUncaughtExceptionHandler(Scrubbing(system))
  }

  private class Scrubbing(private val next: Thread.UncaughtExceptionHandler?) : Thread.UncaughtExceptionHandler {
    override fun uncaughtException(thread: Thread, problem: Throwable) {
      val quiet = runCatching { scrubbed(problem) }.getOrElse {
        // Without memory, even a copy may fail: then the kind alone, and only if that fails too, the original.
        runCatching { Scrubbed(problem.javaClass.name).also { it.stackTrace = problem.stackTrace } }.getOrDefault(problem)
      }
      if (next != null) {
        next.uncaughtException(thread, quiet)
      } else {
        Process.killProcess(Process.myPid())
        exitProcess(10)
      }
    }
  }

  /** The same errors, of the same kinds and from the same lines, without their messages. */
  internal fun scrubbed(problem: Throwable): Throwable = copy(problem, IdentityHashMap(), 0)

  private fun copy(problem: Throwable, copies: IdentityHashMap<Throwable, Throwable>, depth: Int): Throwable {
    copies[problem]?.let { return it }
    val cause = problem.cause?.takeIf { it !== problem && depth < DEPTH }
    val quietCause = cause?.let { copy(it, copies, depth + 1) }
    val quiet = sameKind(problem, quietCause)
    quiet.stackTrace = problem.stackTrace
    copies[problem] = quiet
    if (depth < DEPTH) for (other in problem.suppressed) quiet.addSuppressed(copy(other, copies, depth + 1))
    return quiet
  }

  /**
   * A new error of the same class where it can be made without words, so that a report still names it. Anything else becomes a
   * [Scrubbed], which prints the class's name in its place.
   */
  private fun sameKind(problem: Throwable, cause: Throwable?): Throwable {
    val made = runCatching { problem.javaClass.getConstructor().newInstance() }.getOrNull()
    // Some say something by themselves, or come with their cause already set: those can't be used.
    if (made != null && made.message == null && made.cause == null && (cause == null || runCatching { made.initCause(cause) }.isSuccess)) return made
    return Scrubbed(problem.javaClass.name).also { if (cause != null) it.initCause(cause) }
  }

  /** Stands for an error of a kind that can't be made without its message, and prints as that kind. */
  internal class Scrubbed(private val kind: String) : RuntimeException() {
    override fun toString() = kind
  }
}
