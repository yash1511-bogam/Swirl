package app.bitrig.swirl.ui.cloud

import androidx.annotation.StringRes
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.text.BasicSecureTextField
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import app.bitrig.swirl.R
import app.bitrig.swirl.engine.CloudEncryption
import app.bitrig.swirl.engine.CryptEncoding
import app.bitrig.swirl.engine.CryptNames
import app.bitrig.swirl.ui.add.HintBox
import app.bitrig.swirl.ui.add.Note
import app.bitrig.swirl.ui.add.PlainField
import app.bitrig.swirl.ui.parts.ChoiceRow
import app.bitrig.swirl.ui.parts.Group
import app.bitrig.swirl.ui.parts.OutlinedTextField
import app.bitrig.swirl.ui.parts.SwitchRow
import app.bitrig.swirl.ui.parts.hasLargeText
import app.bitrig.swirl.ui.theme.isMaterial

/** What's typed for encrypting a connection's files before they're uploaded. The passwords only go to the engine. */
internal class EncryptionDraft(val saved: CloudEncryption?) {
  var isOn by mutableStateOf(saved != null)
  var password by mutableStateOf("")
  /** The password once more, so that a typing mistake doesn't lock the files away. */
  var repeated by mutableStateOf("")
  var salt by mutableStateOf("")
  var names by mutableStateOf(saved?.names ?: CryptNames.standard)
  var folderNames by mutableStateOf(saved?.folderNames ?: true)
  var encoding by mutableStateOf(saved?.encoding ?: CryptEncoding.base32)
  var folder by mutableStateOf(saved?.folder.orEmpty())

  /** What has to change before it can be saved. A saved password stays when nothing new is typed. */
  @get:StringRes
  val problem: Int?
    get() = when {
      !isOn -> null
      password.isEmpty() && saved == null -> R.string.crypt_no_password
      password.isNotEmpty() && password != repeated -> R.string.passwords_differ
      !isValidFolder(folder) -> R.string.crypt_invalid_folder
      else -> null
    }

  /** Files that are there already only open with what they were encrypted with. */
  val changesHowFilesAreRead: Boolean
    get() = saved != null && (!isOn || password.isNotEmpty() || names != saved.names || encoding != saved.encoding ||
      (names != CryptNames.off && folderNames != saved.folderNames) || folder.trim('/') != saved.folder.trim('/'))

  /** For `cloud.connect`. Nothing for a connection that has none and gets none, or keeps what it has. */
  val arguments: Map<String, Any?>?
    get() = if (!isOn && saved == null) null else mapOf(
      "on" to isOn, "password" to password, "salt" to salt, "names" to names.name, "folderNames" to folderNames, "encoding" to encoding.name,
      "folder" to folder.trim())

  fun clearTyped() {
    password = ""
    repeated = ""
    salt = ""
  }

  /** As the engine checks it: names that work everywhere, between slashes. */
  private fun isValidFolder(text: String) = text.split('/').filter { it.isNotEmpty() }.map { it.trim() }.all { part ->
    part.isNotEmpty() && part != "." && part != ".." && part.toByteArray().size <= 255 && part.none { it.code < 32 || it.code == 127 }
  }
}

@get:StringRes
private val CryptNames.title
  get() = when (this) {
    CryptNames.standard -> R.string.names_encrypted
    CryptNames.obfuscate -> R.string.names_obfuscated
    CryptNames.off -> R.string.names_not_encrypted
  }

@get:StringRes
private val CryptNames.explanation
  get() = when (this) {
    CryptNames.standard -> R.string.names_encrypted_detail
    CryptNames.obfuscate -> R.string.names_obfuscated_detail
    CryptNames.off -> R.string.names_not_encrypted_detail
  }

@get:StringRes
private val CryptEncoding.title
  get() = when (this) {
    CryptEncoding.base32 -> R.string.encoding_base32
    CryptEncoding.base64 -> R.string.encoding_base64
  }

/** Encrypting a connection's files on this device before they're uploaded, in rclone's format, in both looks. */
@Composable
internal fun EncryptionGroup(draft: EncryptionDraft, isEnabled: Boolean) {
  Column(verticalArrangement = Arrangement.spacedBy(12.dp)) {
    Group(title = stringResource(R.string.encryption)) {
      row { SwitchRow(stringResource(R.string.encrypt_files), draft.isOn, isEnabled = isEnabled) { draft.isOn = it } }
      if (draft.isOn) {
        row {
          ChoiceRow(stringResource(R.string.encryption_names), CryptNames.entries, draft.names, { stringResource(it.title) }, stringResource(draft.names.explanation), isEnabled = isEnabled) {
            draft.names = it
          }
        }
        if (draft.names != CryptNames.off) row { SwitchRow(stringResource(R.string.encrypt_folder_names), draft.folderNames, isEnabled = isEnabled) { draft.folderNames = it } }
        if (draft.names == CryptNames.standard) row {
          ChoiceRow(stringResource(R.string.name_encoding), CryptEncoding.entries, draft.encoding, { stringResource(it.title) }, isEnabled = isEnabled) { draft.encoding = it }
        }
      }
    }
    if (draft.isOn) EncryptionFields(draft, isEnabled)
  }
}

/** The passwords and the folder, once encryption is on. */
@Composable
private fun EncryptionFields(draft: EncryptionDraft, isEnabled: Boolean) {
  Column(verticalArrangement = Arrangement.spacedBy(12.dp)) {
    // The same dots for every length, so they give nothing away.
    val kept = if (draft.saved != null) "••••••••••••" else ""
    val saltHint = if (draft.saved?.hasSalt == true) kept else stringResource(R.string.optional)
    val askRepeat = draft.password.isNotEmpty() || draft.saved == null
    if (isMaterial) {
      SecretField(stringResource(R.string.encryption_password), draft.password, kept, isEnabled, isLast = false, isPassword = false, { draft.password = it }) {}
      if (askRepeat) SecretField(stringResource(R.string.repeat_password), draft.repeated, "", isEnabled, isLast = false, isPassword = false, { draft.repeated = it }) {}
      SecretField(stringResource(R.string.second_password), draft.salt, saltHint, isEnabled, isLast = false, isPassword = false, { draft.salt = it }) {}
      OutlinedTextField(
        draft.folder, { draft.folder = it }, Modifier.fillMaxWidth(), isEnabled, label = { Text(stringResource(R.string.encrypted_folder)) },
        placeholder = { Text(stringResource(R.string.top_folder)) }, singleLine = true, shape = MaterialTheme.shapes.large,
        keyboardOptions = KeyboardOptions(autoCorrectEnabled = false, keyboardType = KeyboardType.Uri, imeAction = ImeAction.Done))
    } else {
      Group {
        row { AppleSecret(stringResource(R.string.encryption_password), draft.password, kept, isEnabled) { draft.password = it } }
        if (askRepeat) row { AppleSecret(stringResource(R.string.repeat_password), draft.repeated, "", isEnabled) { draft.repeated = it } }
        row { AppleSecret(stringResource(R.string.second_password), draft.salt, saltHint, isEnabled) { draft.salt = it } }
        row {
          val label = stringResource(R.string.encrypted_folder)
          FormRow(label) { modifier ->
            PlainField(
              draft.folder, { draft.folder = it }, label, modifier, stringResource(R.string.top_folder), isEnabled, isAtEnd = !hasLargeText,
              keyboardOptions = KeyboardOptions(autoCorrectEnabled = false, keyboardType = KeyboardType.Uri, imeAction = ImeAction.Done))
          }
        }
      }
    }
    Note(stringResource(R.string.second_password_detail))
    val problem = draft.problem
    when {
      problem != null -> Note(stringResource(problem), isProblem = true)
      draft.changesHowFilesAreRead -> Note(stringResource(R.string.crypt_change_warning), isWarning = true)
    }
    Note(stringResource(R.string.crypt_warning), isWarning = true)
    Note(stringResource(R.string.crypt_visibility))
  }
}

/** A secret in a row of the other look, like the connection's own passwords. */
@Composable
private fun AppleSecret(label: String, value: String, hint: String, isEnabled: Boolean, change: (String) -> Unit) = FormRow(label) { modifier ->
  val state = rememberSecret(value, change)
  val style = MaterialTheme.typography.bodyLarge
  val isAtEnd = !hasLargeText
  BasicSecureTextField(
    state, modifier, isEnabled, textStyle = style.copy(color = MaterialTheme.colorScheme.onSurface, textAlign = if (isAtEnd) TextAlign.End else TextAlign.Start),
    keyboardOptions = KeyboardOptions(autoCorrectEnabled = false, keyboardType = KeyboardType.Password, imeAction = ImeAction.Next),
    cursorBrush = SolidColor(MaterialTheme.colorScheme.primary),
    decorator = { content -> HintBox(state.text.isEmpty(), label, hint, MaterialTheme.colorScheme.outline, style, isAtEnd, content = content) })
}
