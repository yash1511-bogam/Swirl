package app.swirl.bridge

import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import android.security.keystore.StrongBoxUnavailableException
import android.util.Log
import androidx.annotation.Keep
import java.security.KeyStore
import java.util.concurrent.CountDownLatch
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

/** The Swift engine in libSwirlBridge.so, built by Android/Bridge/build.sh. Docs/MOBILE.md describes its messages. */
object SwirlNative {
  /** Whether this app was built with the engine in it. The first use loads it. */
  val isAvailable: Boolean by lazy {
    var isLoaded = false
    val ready = CountDownLatch(1)
    // The thread that loads the library becomes the engine's main thread, for as long as the app lives.
    Thread(null, {
      isLoaded = runCatching { System.loadLibrary("SwirlBridge") }.onFailure { Log.e("Swirl", "Couldn't load the engine", it) }.isSuccess
      ready.countDown()
      if (isLoaded) nativeRun()
    }, "Swirl engine", 8L shl 20).apply { isDaemon = true }.start()
    ready.await()
    isLoaded
  }

  fun start(options: String, listener: Listener) {
    check(isAvailable)
    nativeStart(options.toByteArray(), Receiver(listener))
  }

  /** Waits for the answer, so never call it on the main thread. */
  fun call(method: String, arguments: String): String = String(nativeCall(method, arguments.toByteArray()))

  /** Saves everything before it returns. */
  fun stop() = nativeStop()

  fun interface Listener {
    /** Called on a thread of the engine's own. */
    fun onEvent(name: String, json: String)
  }

  private external fun nativeRun()
  private external fun nativeStart(options: ByteArray, receiver: Receiver)
  private external fun nativeCall(method: String, arguments: ByteArray): ByteArray
  private external fun nativeStop()

  /** What the engine calls, from C. */
  private class Receiver(private val listener: Listener) {
    @Keep fun event(name: String, json: ByteArray) = listener.onEvent(name, String(json))
    @Keep fun wrap(key: ByteArray): ByteArray = Vault.wrap(key)
    @Keep fun unwrap(key: ByteArray): ByteArray = Vault.unwrap(key)
  }
}

/**
 * An AES-256 key in the phone's secure hardware, which never leaves it. It wraps the post-quantum key that protects
 * the cloud connections, so their file is useless anywhere else.
 */
private object Vault {
  private const val NAME = "swirl.vault"
  private const val CIPHER = "AES/GCM/NoPadding"

  private fun key(): SecretKey {
    val store = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
    (store.getKey(NAME, null) as? SecretKey)?.let { return it }
    fun make(inStrongBox: Boolean) = KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, "AndroidKeyStore").run {
      init(
        KeyGenParameterSpec.Builder(NAME, KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT).setKeySize(256)
          .setBlockModes(KeyProperties.BLOCK_MODE_GCM).setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
          .setIsStrongBoxBacked(inStrongBox).build())
      generateKey()
    }
    return try { make(inStrongBox = true) } catch (_: StrongBoxUnavailableException) { make(inStrongBox = false) }
  }

  @Synchronized fun wrap(data: ByteArray): ByteArray = Cipher.getInstance(CIPHER).run {
    init(Cipher.ENCRYPT_MODE, key())
    iv + doFinal(data)
  }

  @Synchronized fun unwrap(data: ByteArray): ByteArray = Cipher.getInstance(CIPHER).run {
    init(Cipher.DECRYPT_MODE, key(), GCMParameterSpec(128, data, 0, 12))
    doFinal(data, 12, data.size - 12)
  }
}
