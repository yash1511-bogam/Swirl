package app.bitrig.swirl.engine.remote

import android.annotation.SuppressLint
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import java.math.BigInteger
import java.net.Socket
import java.security.KeyPairGenerator
import java.security.KeyStore
import java.security.MessageDigest
import java.security.Principal
import java.security.PrivateKey
import java.security.SecureRandom
import java.security.cert.CertificateException
import java.security.cert.X509Certificate
import java.security.spec.ECGenParameterSpec
import java.util.Date
import javax.net.ssl.SSLEngine
import javax.net.ssl.X509ExtendedKeyManager
import javax.net.ssl.X509ExtendedTrustManager
import javax.security.auth.x500.X500Principal

/** What's pinned: the SHA-256 of a key's SubjectPublicKeyInfo, as RemoteKit's Certificate.swift defines it. */
object KeyPin {
  /** 30 59 30 13, the OIDs of an EC key and of P-256, and the bit string's header: how every P-256 SubjectPublicKeyInfo begins. */
  private val p256 = byteArrayOf(
    0x30, 0x59, 0x30, 0x13, 0x06, 0x07, 0x2A, 0x86.toByte(), 0x48, 0xCE.toByte(), 0x3D, 0x02, 0x01, 0x06, 0x08, 0x2A, 0x86.toByte(), 0x48,
    0xCE.toByte(), 0x3D, 0x03, 0x01, 0x07, 0x03, 0x42, 0x00,
  )

  /** Keys of another kind are refused, as on every other system. */
  fun isP256(spki: ByteArray) =
    spki.size == p256.size + 65 && spki.copyOfRange(0, p256.size).contentEquals(p256) && spki[p256.size] == 0x04.toByte()

  fun fingerprint(spki: ByteArray): ByteArray = MessageDigest.getInstance("SHA-256").digest(spki)

  /** In constant time, so that how long it takes says nothing about how much was right. */
  fun same(a: ByteArray, b: ByteArray) = MessageDigest.isEqual(a, b)

  private const val DIGITS = "0123456789abcdef"

  fun hex(bytes: ByteArray): String = buildString(bytes.size * 2) {
    for (byte in bytes) append(DIGITS[byte.toInt() shr 4 and 0xF]).append(DIGITS[byte.toInt() and 0xF])
  }

  fun fromHex(text: String): ByteArray? {
    if (text.length % 2 != 0) return null
    val result = ByteArray(text.length / 2)
    for (index in result.indices) {
      val high = Character.digit(text[index * 2], 16)
      val low = Character.digit(text[index * 2 + 1], 16)
      if (high < 0 || low < 0) return null
      result[index] = (high shl 4 or low).toByte()
    }
    return result
  }

  /** As people compare it, in groups of four hexadecimal digits, the way the server shows it. */
  fun shown(fingerprint: ByteArray) = hex(fingerprint).uppercase().chunked(4).joinToString(" ")
}

/**
 * Accepts the server's certificate only for its key: the one from pairing, or, while pairing by code, any P-256 key, which CPace
 * proves afterwards. Neither the chain, nor dates, nor names count, because nobody vouches for a Swirl server's certificate.
 * @param pin The SHA-256 of the server's SubjectPublicKeyInfo, or null while pairing by code.
 */
@SuppressLint("CustomX509TrustManager") // The key that pairing pinned is the only thing a Swirl server can be recognized by.
class PinnedTrust(private val pin: ByteArray?) : X509ExtendedTrustManager() {
  /** The fingerprint of the key that was accepted. */
  @Volatile var serverKey: ByteArray? = null
    private set
  /** Whether a key was turned away, which means another server answered, or someone in between. */
  @Volatile var refused = false
    private set

  /** The decision, for the key in the server's first certificate. */
  fun decide(spki: ByteArray?): ByteArray {
    if (spki == null || !KeyPin.isP256(spki)) {
      refused = true
      throw CertificateException("Not a P-256 key")
    }
    val seen = KeyPin.fingerprint(spki)
    if (pin != null && !KeyPin.same(seen, pin)) {
      refused = true
      throw CertificateException("Not the paired server's key")
    }
    serverKey = seen
    return seen
  }

  private fun decide(chain: Array<out X509Certificate>?) {
    decide(chain?.firstOrNull()?.publicKey?.encoded)
  }

  override fun checkServerTrusted(chain: Array<out X509Certificate>?, authType: String?) = decide(chain)
  override fun checkServerTrusted(chain: Array<out X509Certificate>?, authType: String?, socket: Socket?) = decide(chain)
  override fun checkServerTrusted(chain: Array<out X509Certificate>?, authType: String?, engine: SSLEngine?) = decide(chain)

  // Android only connects to servers, and never takes connections.
  override fun checkClientTrusted(chain: Array<out X509Certificate>?, authType: String?) {
    throw CertificateException("Not a server")
  }

  override fun checkClientTrusted(chain: Array<out X509Certificate>?, authType: String?, socket: Socket?) {
    throw CertificateException("Not a server")
  }

  override fun checkClientTrusted(chain: Array<out X509Certificate>?, authType: String?, engine: SSLEngine?) {
    throw CertificateException("Not a server")
  }

  override fun getAcceptedIssuers(): Array<X509Certificate> = emptyArray()
}

/**
 * This device's key for remote control: P-256, made in the Android Keystore, which never lets it out. The Keystore makes a self-signed
 * certificate for it named "Swirl", which is all that servers need: they pin the key (Docs/REMOTE.md, "Android").
 */
object DeviceKey {
  private const val ALIAS = "swirl-remote"
  private const val STORE = "AndroidKeyStore"

  private class Identity(val key: PrivateKey, val certificate: X509Certificate)

  @Volatile private var identity: Identity? = null

  /** Makes the key the first time. Slow then, so never on the main thread. */
  @Synchronized
  private fun identity(): Identity {
    identity?.let { return it }
    val store = KeyStore.getInstance(STORE).apply { load(null) }
    var key = store.getKey(ALIAS, null) as? PrivateKey
    var certificate = store.getCertificate(ALIAS) as? X509Certificate
    if (key == null || certificate == null || !KeyPin.isP256(certificate.publicKey.encoded)) {
      store.deleteEntry(ALIAS)
      val generator = KeyPairGenerator.getInstance(KeyProperties.KEY_ALGORITHM_EC, STORE)
      generator.initialize(
        KeyGenParameterSpec.Builder(ALIAS, KeyProperties.PURPOSE_SIGN)
          .setAlgorithmParameterSpec(ECGenParameterSpec("secp256r1"))
          // TLS hands the key what it signs already hashed (NONEwithECDSA), and the certificate is signed with SHA-256.
          .setDigests(KeyProperties.DIGEST_NONE, KeyProperties.DIGEST_SHA256)
          // No names of people or devices, and valid until the end of 9999, like the certificates of RemoteKit.
          .setCertificateSubject(X500Principal("CN=Swirl"))
          .setCertificateSerialNumber(BigInteger(126, SecureRandom()).setBit(126))
          .setCertificateNotBefore(Date(System.currentTimeMillis() - 86_400_000L))
          .setCertificateNotAfter(Date(253_402_300_799_000L))
          .build(),
      )
      generator.generateKeyPair()
      key = store.getKey(ALIAS, null) as PrivateKey
      certificate = store.getCertificate(ALIAS) as X509Certificate
    }
    return Identity(key, certificate).also { identity = it }
  }

  /** The SHA-256 of this device's SubjectPublicKeyInfo, which servers pin. */
  fun fingerprint(): ByteArray = KeyPin.fingerprint(identity().certificate.publicKey.encoded)

  /** Shows this device's certificate to the server that asks for one. */
  fun keyManager(): X509ExtendedKeyManager {
    val identity = identity()
    return object : X509ExtendedKeyManager() {
      override fun chooseClientAlias(keyType: Array<out String>?, issuers: Array<out Principal>?, socket: Socket?) = ALIAS
      override fun chooseEngineClientAlias(keyType: Array<out String>?, issuers: Array<out Principal>?, engine: SSLEngine?) = ALIAS
      override fun getClientAliases(keyType: String?, issuers: Array<out Principal>?) = arrayOf(ALIAS)
      override fun getServerAliases(keyType: String?, issuers: Array<out Principal>?): Array<String>? = null
      override fun chooseServerAlias(keyType: String?, issuers: Array<out Principal>?, socket: Socket?): String? = null
      override fun getCertificateChain(alias: String?): Array<X509Certificate>? = if (alias == ALIAS) arrayOf(identity.certificate) else null
      override fun getPrivateKey(alias: String?): PrivateKey? = if (alias == ALIAS) identity.key else null
    }
  }
}
