package app.bitrig.swirl.ui.cloud

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import app.bitrig.swirl.R
import app.bitrig.swirl.ui.add.Note
import app.bitrig.swirl.ui.parts.OutlinedTextField
import app.bitrig.swirl.ui.theme.LocalStatusColors
import app.bitrig.swirl.ui.theme.isMaterial
import java.util.Base64

/**
 * The step before Swirl trusts an SFTP server's key: what it means, the key's fingerprint, and a field for the one the
 * server's owner gave, which is compared while it's typed. The engine compares it once more with the server's keys when
 * the person trusts it, also with an MD5 fingerprint or one of another of its keys.
 * @param message What the engine says, which ends with the fingerprint.
 */
@Composable
fun ServerKeyCheck(message: String, fingerprint: String, typed: String, change: (String) -> Unit, isEnabled: Boolean) {
  val shown = stringResource(R.string.fingerprint_shown)
  Column(Modifier.fillMaxWidth(), Arrangement.spacedBy(10.dp)) {
    Note(message.replace(fingerprint, "").trim(), isWarning = true)
    // In one line, because a hyphen where it breaks would look like a part of it.
    SelectionContainer(Modifier.padding(horizontal = if (isMaterial) 12.dp else 20.dp)) {
      Text(
        fingerprint, Modifier.semantics { contentDescription = "$shown: $fingerprint" }, fontFamily = FontFamily.Monospace, fontWeight = FontWeight.Medium,
        maxLines = 1, overflow = TextOverflow.Visible, softWrap = false, style = MaterialTheme.typography.bodySmall)
    }
    OutlinedTextField(
      typed, change, Modifier.fillMaxWidth().heightIn(min = 48.dp).padding(horizontal = if (isMaterial) 0.dp else 16.dp), isEnabled,
      textStyle = MaterialTheme.typography.bodyMedium.copy(fontFamily = FontFamily.Monospace), label = { Text(stringResource(R.string.fingerprint_given)) },
      placeholder = { Text(stringResource(R.string.fingerprint_prompt)) }, keyboardOptions = KeyboardOptions(autoCorrectEnabled = false, keyboardType = KeyboardType.Ascii),
      shape = MaterialTheme.shapes.large)
    Fingerprints.isSame(fingerprint, typed)?.let { isSame ->
      val color = if (isSame) MaterialTheme.colorScheme.primary else LocalStatusColors.current.error
      Row(
        Modifier.fillMaxWidth().padding(horizontal = if (isMaterial) 12.dp else 20.dp).semantics { liveRegion = LiveRegionMode.Polite }, Arrangement.spacedBy(8.dp),
        Alignment.CenterVertically) {
        Icon(painterResource(if (isSame) R.drawable.ic_check_circle else R.drawable.ic_error), null, Modifier.size(20.dp), color)
        Text(stringResource(if (isSame) R.string.fingerprint_same else R.string.fingerprint_different), color = color, style = MaterialTheme.typography.bodyMedium)
      }
    }
  }
}

/** Reads fingerprints the way the engine's ServerKey.isSame does, for saying while someone types whether it's the one shown. */
object Fingerprints {
  /** Whether [typed] is the SHA-256 fingerprint [shown], or null while it isn't one at all, such as an MD5 one. */
  fun isSame(shown: String, typed: String): Boolean? {
    val value = sha256(typed) ?: return null
    val expected = sha256(shown) ?: return null
    return value.contentEquals(expected)
  }

  /** The 32 bytes of a SHA-256 fingerprint: OpenSSH's base64 after "SHA256:", with or without its "=", or hexadecimal. */
  fun sha256(text: String): ByteArray? {
    val trimmed = text.trim()
    val start = trimmed.indexOf("SHA256:", ignoreCase = true)
    val value = if (start >= 0) trimmed.substring(start + 7).takeWhile { it.isLetterOrDigit() && it.code < 128 || it in "+/=:" } else trimmed
    hex(value)?.takeIf { it.size == 32 }?.let { return it }
    if (start < 0 && hex(value) != null) return null
    val bare = value.trimEnd('=')
    if (bare.isEmpty() || !bare.all { it.code < 128 && (it.isLetterOrDigit() || it == '+' || it == '/') }) return null
    return runCatching { Base64.getDecoder().decode(bare + "=".repeat((4 - bare.length % 4) % 4)) }.getOrNull()?.takeIf { it.size == 32 }
  }

  private fun hex(text: String): ByteArray? {
    val digits = text.filter { it != ':' && it != ' ' }
    if (digits.isEmpty() || digits.length % 2 != 0 || !digits.all { it.isDigit() && it.code < 128 || it.lowercaseChar() in 'a'..'f' }) return null
    return ByteArray(digits.length / 2) { ((Character.digit(digits[it * 2], 16) shl 4) or Character.digit(digits[it * 2 + 1], 16)).toByte() }
  }
}
