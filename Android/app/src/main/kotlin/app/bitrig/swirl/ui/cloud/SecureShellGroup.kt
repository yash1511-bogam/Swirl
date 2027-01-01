package app.bitrig.swirl.ui.cloud

import android.content.Intent
import android.net.Uri
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.text.input.TextObfuscationMode
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateListOf
import androidx.compose.runtime.mutableStateMapOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalResources
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import app.bitrig.swirl.R
import app.bitrig.swirl.engine.CloudField
import app.bitrig.swirl.engine.CloudProvider
import app.bitrig.swirl.engine.EngineException
import app.bitrig.swirl.engine.SshCertificate
import app.bitrig.swirl.engine.SshInfo
import app.bitrig.swirl.engine.SshPublicKey
import app.bitrig.swirl.system.DeviceKeys
import app.bitrig.swirl.system.Format
import app.bitrig.swirl.system.Links
import app.bitrig.swirl.system.readUpTo
import app.bitrig.swirl.store.Swirl
import app.bitrig.swirl.ui.add.Note
import app.bitrig.swirl.ui.parts.ChoiceRow
import app.bitrig.swirl.ui.parts.Group
import app.bitrig.swirl.ui.parts.IconButton
import app.bitrig.swirl.ui.parts.LinkRow
import app.bitrig.swirl.ui.parts.OutlinedSecureTextField
import app.bitrig.swirl.ui.parts.OutlinedTextField
import app.bitrig.swirl.ui.parts.Row
import app.bitrig.swirl.ui.parts.SwitchRow
import app.bitrig.swirl.ui.parts.title
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

/**
 * What's chosen for an SFTP connection's SSH: a key made in the Keystore, a certificate, authorities whose host
 * certificates prove the server, and a server it's reached through. Passwords and keys only go to the engine, with
 * `cloud.connect`, and a key made here that isn't saved is removed from the Keystore again.
 */
internal class SshDraft(private val saved: SshInfo?) {
  var made by mutableStateOf<DeviceKeys.Made?>(null)
  var madeKey by mutableStateOf<SshPublicKey?>(null)
  var protection by mutableStateOf("presence")
  var removesKey by mutableStateOf(false)
  /** A new certificate's text, or "" to remove the saved one. Null keeps what's saved. */
  var certificate by mutableStateOf<String?>(null)
  var certificateInfo by mutableStateOf(saved?.certificate)
  val authorities = mutableStateListOf<String>().apply { saved?.authorities?.forEach { add(it.line) } }
  var authorityText by mutableStateOf("")
  var isThrough by mutableStateOf(saved?.jump != null)
  val jump = mutableStateMapOf<CloudField, String>().apply {
    saved?.jump?.let { server ->
      put(CloudField.host, server.host)
      server.port?.let { put(CloudField.port, it) }
    }
  }
  var problem by mutableStateOf<String?>(null)
  private var isSaved = false

  val savedKey get() = saved?.deviceKey?.takeIf { !removesKey }
  val hasDeviceKey get() = made != null || savedKey?.isThisDevice == true
  val savedJump get() = saved?.jump

  /** For `cloud.connect`. Nothing when nothing changed. */
  val arguments: Map<String, Any?>?
    get() = buildMap<String, Any?> {
      val key = made
      if (key != null) {
        put("deviceKey", mapOf("alias" to key.alias, "publicKey" to key.publicKey, "isStrongBox" to key.isStrongBox, "protection" to protection, "comment" to comment))
      } else if (removesKey) {
        put("deviceKey", null)
      }
      certificate?.let { put("certificate", it) }
      if (authorities.toList() != saved?.authorities?.map { it.line }.orEmpty()) put("authorities", authorities.toList())
      if (isThrough) {
        put("jump", listOf(CloudField.host, CloudField.port, CloudField.username, CloudField.password, CloudField.privateKey).associate { it.name to jump[it].orEmpty().let { text -> if (it == CloudField.privateKey) text else text.trim() } })
      } else if (saved?.jump != null) {
        put("jump", null)
      }
    }.ifEmpty { null }

  val comment get() = "swirl-android-" + java.time.LocalDate.now()

  /** Once it's saved: a key that was replaced is removed from the Keystore. */
  fun saved() {
    isSaved = true
    if (made != null || removesKey) saved?.deviceKey?.alias?.let(DeviceKeys::remove)
  }

  /** When the form closes without saving, a key made in it isn't needed. */
  fun leave() {
    if (!isSaved) made?.let { DeviceKeys.remove(it.alias) }
  }

  fun clearTyped() {
    jump.remove(CloudField.password)
    jump.remove(CloudField.privateKey)
  }
}

/** The protections a key can have, as the Keystore offers them. */
private val protections = listOf("none", "presence", "biometry")

@Composable
private fun protectionName(protection: String) = stringResource(
  when (protection) {
    "none" -> R.string.ssh_dont_ask
    "biometry" -> R.string.ssh_biometrics_only
    else -> R.string.ssh_biometrics_or_lock
  })

/** An SFTP connection's key on this phone, certificate, authorities and server in between, in both looks. */
@Composable
internal fun SecureShellGroup(draft: SshDraft, swirl: Swirl, isEnabled: Boolean) {
  val context = LocalContext.current
  val resources = LocalResources.current
  val scope = rememberCoroutineScope()
  val shownServer by swirl.remote.chosen.collectAsStateWithLifecycle()
  DisposableEffect(draft) { onDispose { draft.leave() } }
  fun fail(e: Throwable) {
    draft.problem = (e as? EngineException)?.message ?: e.localizedMessage
  }
  fun readCertificate(text: String) {
    scope.launch {
      try {
        val line = draft.madeKey?.line ?: draft.savedKey?.line
        draft.certificateInfo = swirl.call(SshCertificate.serializer(), "ssh.certificate", "text" to text, "publicKey" to line)
        draft.certificate = text.trim()
        draft.problem = null
      } catch (e: EngineException) {
        fail(e)
      }
    }
  }
  val picker = rememberLauncherForActivityResult(ActivityResultContracts.OpenDocument()) { uri: Uri? ->
    if (uri == null) return@rememberLauncherForActivityResult
    scope.launch {
      // A certificate is a line. Anything much larger isn't one.
      val text = withContext(Dispatchers.IO) { runCatching { context.contentResolver.openInputStream(uri)?.use { it.readUpTo(32_768) } }.getOrNull() }
      if (text == null) draft.problem = resources.getString(R.string.ssh_not_a_certificate) else readCertificate(String(text))
    }
  }

  Column(verticalArrangement = Arrangement.spacedBy(12.dp)) {
    val key = draft.madeKey?.let { it.line to it.fingerprint } ?: draft.savedKey?.let { it.line to it.fingerprint }
    // A key in this phone's Keystore can't sign for a connection of a server that's shown.
    if (shownServer == null) Group(title = stringResource(R.string.ssh_key_on_device), footer = stringResource(R.string.ssh_key_footer)) {
      if (key != null) {
        row { Row(stringResource(R.string.ssh_key_fingerprint), detail = key.second) }
        if (draft.made == null && draft.savedKey?.isThisDevice == false) row { Row(stringResource(R.string.ssh_key_elsewhere)) }
        row { LinkRow(stringResource(R.string.ssh_copy_public_key), isEnabled = isEnabled) { Links.copy(context, key.first) } }
        row {
          LinkRow(stringResource(R.string.ssh_share_public_key), isEnabled = isEnabled) {
            val send = Intent(Intent.ACTION_SEND).setType("text/plain").putExtra(Intent.EXTRA_TEXT, key.first)
            context.startActivity(Intent.createChooser(send, null))
          }
        }
        row {
          LinkRow(stringResource(R.string.ssh_remove_key), isEnabled = isEnabled) {
            draft.made?.let { DeviceKeys.remove(it.alias) }
            draft.made = null
            draft.madeKey = null
            draft.removesKey = draft.savedKey != null || draft.removesKey
          }
        }
      } else {
        row { ChoiceRow(stringResource(R.string.ssh_confirm_with), protections, draft.protection, { protectionName(it) }, isEnabled = isEnabled) { draft.protection = it } }
        row {
          LinkRow(stringResource(R.string.ssh_make_key), isEnabled = isEnabled) {
            scope.launch {
              try {
                val made = withContext(Dispatchers.IO) { DeviceKeys.make(draft.protection) }
                draft.madeKey = swirl.call(SshPublicKey.serializer(), "ssh.deviceKey", "publicKey" to made.publicKey, "comment" to draft.comment)
                draft.made = made
                draft.problem = null
              } catch (e: Exception) {
                fail(e)
              }
            }
          }
        }
      }
    } else Note(stringResource(R.string.ssh_key_server_note))
    Group(title = stringResource(R.string.ssh_certificate)) {
      val info = draft.certificateInfo.takeIf { draft.certificate != "" }
      if (info != null) {
        row {
          val validity = when {
            info.validUntil != null && !info.isValid && info.validUntil * 1000 < System.currentTimeMillis() -> stringResource(R.string.ssh_expired_on, Format.day(info.validUntil))
            info.validFrom != null && !info.isValid -> stringResource(R.string.ssh_valid_from, Format.day(info.validFrom))
            info.validUntil != null -> stringResource(R.string.ssh_valid_until, Format.day(info.validUntil))
            else -> stringResource(R.string.ssh_valid_without_end)
          }
          val names = if (info.principals.isEmpty()) stringResource(R.string.ssh_any_user) else stringResource(R.string.ssh_for_names, info.principals.joinToString(", "))
          Row(info.identity.ifEmpty { names }, detail = "$names\n$validity", detailColor = if (info.isValid) MaterialTheme.colorScheme.onSurfaceVariant else MaterialTheme.colorScheme.error)
        }
      }
      row { LinkRow(stringResource(R.string.choose_file), isEnabled = isEnabled) { picker.launch(arrayOf("*/*")) } }
      row { LinkRow(stringResource(R.string.paste), isEnabled = isEnabled) { Links.clipboard(context)?.let(::readCertificate) } }
      if (info != null) row {
        LinkRow(stringResource(R.string.remove), isEnabled = isEnabled) {
          draft.certificate = ""
          draft.certificateInfo = null
        }
      }
    }
    Group(title = stringResource(R.string.ssh_trusted_authorities), footer = stringResource(R.string.ssh_authorities_footer)) {
      draft.authorities.forEach { line ->
        row {
          val parts = line.trim().split(' ')
          val names = if (parts.firstOrNull() == "@cert-authority") parts.getOrNull(1) else null
          Row(names ?: stringResource(R.string.ssh_this_server_only), detail = parts.firstOrNull { it.length > 40 }?.take(24)?.plus("…"), isEnabled = isEnabled) {
            IconButton({ draft.authorities.remove(line) }, enabled = isEnabled) { Icon(painterResource(R.drawable.ic_close), stringResource(R.string.remove)) }
          }
        }
      }
    }
    OutlinedTextField(
      draft.authorityText, { draft.authorityText = it }, Modifier.fillMaxWidth(), isEnabled, label = { Text(stringResource(R.string.ssh_authority)) },
      placeholder = { Text(stringResource(R.string.ssh_paste_authority)) }, singleLine = true, shape = MaterialTheme.shapes.large)
    if (draft.authorityText.isNotBlank()) LinkRow(stringResource(R.string.add), isEnabled = isEnabled) {
      val text = draft.authorityText.trim()
      scope.launch {
        try {
          swirl.call("ssh.authority", "text" to text)
          if (text !in draft.authorities && draft.authorities.size < 16) draft.authorities.add(text)
          draft.authorityText = ""
          draft.problem = null
        } catch (e: EngineException) {
          fail(e)
        }
      }
    }
    Group {
      row { SwitchRow(stringResource(R.string.ssh_connect_through), draft.isThrough, isEnabled = isEnabled) { draft.isThrough = it } }
    }
    if (draft.isThrough) JumpFields(draft, isEnabled)
    draft.problem?.let { Note(it, isProblem = true) }
  }
}

/** The server in between: its address and its own credentials, which aren't shown again once saved. */
@Composable
private fun JumpFields(draft: SshDraft, isEnabled: Boolean) {
  val saved = draft.savedJump
  val context = LocalContext.current
  val resources = LocalResources.current
  Column(verticalArrangement = Arrangement.spacedBy(12.dp)) {
    for (field in listOf(CloudField.host, CloudField.port, CloudField.username, CloudField.password)) {
      val isKept = when (field) {
        CloudField.username -> saved?.hasUsername == true
        CloudField.password -> saved?.hasPassword == true
        else -> false
      }
      val hint = if (isKept) "••••••••••••" else if (field == CloudField.password || field == CloudField.port) stringResource(R.string.optional) else ""
      val label = stringResource(CloudProvider.sftp.title(field))
      if (field == CloudField.password) {
        // Never readable on the screen.
        OutlinedSecureTextField(
          rememberSecret(draft.jump[field].orEmpty()) { draft.jump[field] = it }, Modifier.fillMaxWidth(), isEnabled, label = { Text(label) }, placeholder = { Text(hint) },
          textObfuscationMode = TextObfuscationMode.Hidden, shape = MaterialTheme.shapes.large)
      } else {
        OutlinedTextField(
          draft.jump[field].orEmpty(), { draft.jump[field] = it }, Modifier.fillMaxWidth(), isEnabled, label = { Text(label) }, placeholder = { Text(hint) }, singleLine = true,
          shape = MaterialTheme.shapes.large,
          keyboardOptions = KeyboardOptions(keyboardType = when (field) {
            CloudField.port -> KeyboardType.Number
            CloudField.host -> KeyboardType.Uri
            else -> KeyboardType.Text
          }))
      }
    }
    val hasKey = !draft.jump[CloudField.privateKey].isNullOrEmpty() || saved?.hasKey == true
    LinkRow(stringResource(if (hasKey) R.string.ssh_replace_private_key else R.string.ssh_paste_private_key), isEnabled = isEnabled) {
      val text = Links.clipboard(context).orEmpty()
      if (text.contains("PRIVATE KEY")) draft.jump[CloudField.privateKey] = text else draft.problem = resources.getString(R.string.not_a_key)
    }
    Text(stringResource(R.string.ssh_jump_explanation), Modifier.padding(horizontal = 16.dp), color = MaterialTheme.colorScheme.onSurfaceVariant, style = MaterialTheme.typography.bodySmall)
  }
}
