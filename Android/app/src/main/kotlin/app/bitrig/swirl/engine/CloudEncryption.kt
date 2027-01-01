package app.bitrig.swirl.engine

import kotlinx.serialization.Serializable

/** What happens to names when a connection's files are encrypted, by the engine's names (`CloudEncryption.Names`). */
@Serializable
enum class CryptNames { standard, obfuscate, off }

/** How encrypted names are written, by the engine's names (`CloudEncryption.Encoding`). */
@Serializable
enum class CryptEncoding { base32, base64 }

/**
 * How a connection's files are encrypted before they're uploaded, in rclone's format. Its passwords never leave the
 * engine: `hasSalt` only says whether there's a second one.
 */
@Serializable
data class CloudEncryption(
  val names: CryptNames = CryptNames.standard,
  val folderNames: Boolean = true,
  val encoding: CryptEncoding = CryptEncoding.base32,
  val folder: String = "",
  val hasSalt: Boolean = false,
)
