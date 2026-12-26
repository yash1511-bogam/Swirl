package app.bitrig.swirl.system

import android.util.Log
import kotlinx.coroutines.CancellationException

/** For what's good to have but not worth telling anyone about when it doesn't work. */
inline fun attempt(work: () -> Unit) {
  try {
    work()
  } catch (e: CancellationException) {
    throw e
  } catch (e: Exception) {
    Log.w("Swirl", "Didn't work", e)
  }
}
