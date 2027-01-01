package app.bitrig.swirl.system

import android.app.Activity
import android.app.KeyguardManager
import android.content.Context
import android.hardware.biometrics.BiometricManager
import android.hardware.biometrics.BiometricPrompt
import android.os.Build
import android.os.CancellationSignal
import android.os.SystemClock
import app.bitrig.swirl.R
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow

/**
 * Covers the app's screens until the person shows it's them, with a fingerprint, their face or the phone's code, when they
 * turned the lock on. It keeps others from looking into Swirl on a phone that's unlocked. It doesn't encrypt anything
 * more: the app's files are in Android's credential-encrypted storage either way (Docs/SECURITY-MODEL.md). The Mac, iPhone
 * and iPad have theirs in App/Model/AppLock.swift.
 */
object AppLock {
  /** A short trip away, such as to pick a file in another app, doesn't lock it. */
  private const val GRACE = 30_000L
  private val locked = MutableStateFlow(true)
  val isLocked: StateFlow<Boolean> = locked.asStateFlow()
  /** When the app went away, or 0 while it's in front. */
  private var leftAt = 0L
  private var hasStarted = false
  private var isAsking = false

  /** Whether the phone has a code, without which there's nothing to ask for. */
  fun canAsk(context: Context) = context.getSystemService(KeyguardManager::class.java)?.isDeviceSecure == true

  /** When the main screen is in front again. It asks at once if it's locked. */
  fun cameBack(activity: Activity, isOn: Boolean) {
    if (!isOn) {
      locked.value = false
      leftAt = 0
      return
    }
    if (!hasStarted || (leftAt != 0L && SystemClock.elapsedRealtime() - leftAt >= GRACE)) locked.value = true
    hasStarted = true
    leftAt = 0
    if (locked.value) unlock(activity)
  }

  fun wentAway(isOn: Boolean) {
    if (isOn && leftAt == 0L) leftAt = SystemClock.elapsedRealtime()
  }

  /** Asks Android. The screens stay covered until it says yes. */
  fun unlock(activity: Activity) {
    if (!locked.value || isAsking) return
    // A lock that can't open would only lock the person out.
    if (!canAsk(activity)) {
      locked.value = false
      return
    }
    isAsking = true
    ask(activity) { isYes ->
      isAsking = false
      if (isYes) locked.value = false
    }
  }

  /** Asks first, so that the lock is known to open before it's needed. */
  fun turnOn(activity: Activity, done: (Boolean) -> Unit) {
    if (!canAsk(activity)) return done(false)
    ask(activity) { isYes ->
      if (isYes) {
        locked.value = false
        hasStarted = true
      }
      done(isYes)
    }
  }

  private fun ask(activity: Activity, answer: (Boolean) -> Unit) {
    val builder = BiometricPrompt.Builder(activity).setTitle(activity.getString(R.string.unlock_swirl))
    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
      builder.setAllowedAuthenticators(BiometricManager.Authenticators.BIOMETRIC_STRONG or BiometricManager.Authenticators.DEVICE_CREDENTIAL)
    } else {
      @Suppress("DEPRECATION") // Its successor starts with version 30.
      builder.setDeviceCredentialAllowed(true)
    }
    builder.build().authenticate(
      CancellationSignal(), activity.mainExecutor,
      object : BiometricPrompt.AuthenticationCallback() {
        override fun onAuthenticationSucceeded(result: BiometricPrompt.AuthenticationResult) = answer(true)
        override fun onAuthenticationError(errorCode: Int, errString: CharSequence) = answer(false)
      })
  }
}
