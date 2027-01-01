package app.bitrig.swirl.system

import android.app.Activity
import android.hardware.biometrics.BiometricManager
import android.hardware.biometrics.BiometricPrompt
import android.os.Build
import android.os.CancellationSignal
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyInfo
import android.security.keystore.KeyProperties
import android.security.keystore.StrongBoxUnavailableException
import android.util.Base64
import app.bitrig.swirl.R
import java.lang.ref.WeakReference
import java.security.KeyFactory
import java.security.KeyPairGenerator
import java.security.KeyStore
import java.security.PrivateKey
import java.security.Signature
import java.security.spec.ECGenParameterSpec
import java.util.UUID
import kotlin.coroutines.resume
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull

/**
 * Keys for signing in to SSH servers that the phone's Keystore makes and keeps, in StrongBox where it has one: EC P-256,
 * whose private half never leaves the secure hardware. The engine asks for each signature (`ssh.sign`); a key that wants the
 * person asks with a fingerprint, the face or, from Android 11 on, the screen lock, which needs Swirl on the screen.
 */
object DeviceKeys {
  private const val STORE = "AndroidKeyStore"

  /** The screen in front, for the system's question. Set by MainActivity while it's started. */
  @Volatile var front: WeakReference<Activity>? = null

  /** A key that was made: the Keystore's name for it, its public key as X.509 has it, in base64, and where it's kept. */
  data class Made(val alias: String, val publicKey: String, val isStrongBox: Boolean)

  /** @param protection "none", "presence" (fingerprint, face or screen lock) or "biometry" (only a fingerprint or face set up now). */
  fun make(protection: String): Made {
    val alias = "swirl.ssh.${UUID.randomUUID()}"
    fun spec(inStrongBox: Boolean) = KeyGenParameterSpec.Builder(alias, KeyProperties.PURPOSE_SIGN)
      .setAlgorithmParameterSpec(ECGenParameterSpec("secp256r1"))
      .setDigests(KeyProperties.DIGEST_SHA256)
      .setIsStrongBoxBacked(inStrongBox)
      .apply {
        if (protection != "none") {
          setUserAuthenticationRequired(true)
          // Each signature is confirmed. Before Android 11, only with a fingerprint or face.
          if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            val kinds = if (protection == "biometry") KeyProperties.AUTH_BIOMETRIC_STRONG else KeyProperties.AUTH_BIOMETRIC_STRONG or KeyProperties.AUTH_DEVICE_CREDENTIAL
            setUserAuthenticationParameters(0, kinds)
          }
          setInvalidatedByBiometricEnrollment(protection == "biometry")
        }
      }
      .build()
    val generator = KeyPairGenerator.getInstance(KeyProperties.KEY_ALGORITHM_EC, STORE)
    val (pair, isStrongBox) = try {
      generator.initialize(spec(inStrongBox = true))
      generator.generateKeyPair() to true
    } catch (_: StrongBoxUnavailableException) {
      generator.initialize(spec(inStrongBox = false))
      generator.generateKeyPair() to false
    }
    return Made(alias, Base64.encodeToString(pair.public.encoded, Base64.NO_WRAP), isStrongBox)
  }

  /** Removes a key that's no longer used. One that isn't there is fine. */
  fun remove(alias: String) {
    if (!alias.startsWith("swirl.ssh.")) return
    attempt { KeyStore.getInstance(STORE).apply { load(null) }.deleteEntry(alias) }
  }

  /** SHA-256 with ECDSA, DER as Java makes it, or null when it can't sign or nobody confirmed it within two minutes. */
  suspend fun sign(alias: String, data: ByteArray, server: String, asks: Boolean): ByteArray? {
    val key = withContext(Dispatchers.IO) { KeyStore.getInstance(STORE).apply { load(null) }.getKey(alias, null) as? PrivateKey } ?: return null
    val signature = Signature.getInstance("SHA256withECDSA")
    signature.initSign(key)
    if (!asks) return withContext(Dispatchers.IO) {
      signature.update(data)
      signature.sign()
    }
    val activity = front?.get() ?: return null
    return withTimeoutOrNull(120_000) { withContext(Dispatchers.Main) { confirm(activity, key, signature, data, server) } }
  }

  /** The system's question, bound to this one signature, so nothing else can be signed with it. */
  private suspend fun confirm(activity: Activity, key: PrivateKey, signature: Signature, data: ByteArray, server: String): ByteArray? =
    suspendCancellableCoroutine { continuation ->
      val builder = BiometricPrompt.Builder(activity).setTitle(activity.getString(R.string.ssh_sign_in_to, server))
      val cancel = CancellationSignal()
      continuation.invokeOnCancellation { cancel.cancel() }
      if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R && allowsScreenLock(key)) {
        builder.setAllowedAuthenticators(BiometricManager.Authenticators.BIOMETRIC_STRONG or BiometricManager.Authenticators.DEVICE_CREDENTIAL)
      } else {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) builder.setAllowedAuthenticators(BiometricManager.Authenticators.BIOMETRIC_STRONG)
        builder.setNegativeButton(activity.getString(R.string.cancel), activity.mainExecutor) { _, _ -> if (continuation.isActive) continuation.resume(null) }
      }
      builder.build().authenticate(
        BiometricPrompt.CryptoObject(signature), cancel, activity.mainExecutor,
        object : BiometricPrompt.AuthenticationCallback() {
          override fun onAuthenticationSucceeded(result: BiometricPrompt.AuthenticationResult) {
            val signed = runCatching {
              val confirmed = result.cryptoObject?.signature ?: signature
              confirmed.update(data)
              confirmed.sign()
            }.getOrNull()
            if (continuation.isActive) continuation.resume(signed)
          }

          override fun onAuthenticationError(errorCode: Int, errString: CharSequence) {
            if (continuation.isActive) continuation.resume(null)
          }
        })
    }

  /** Whether the key takes the screen lock too, which the system only says from Android 11 on. */
  private fun allowsScreenLock(key: PrivateKey): Boolean {
    if (Build.VERSION.SDK_INT < Build.VERSION_CODES.R) return false
    val info = runCatching { KeyFactory.getInstance(key.algorithm, STORE).getKeySpec(key, KeyInfo::class.java) }.getOrNull() ?: return false
    return (info.userAuthenticationType and KeyProperties.AUTH_DEVICE_CREDENTIAL) != 0
  }
}
