package app.bitrig.swirl.ui.cloud

import android.content.Intent
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.text.input.TextObfuscationMode
import androidx.compose.foundation.text.input.clearText
import androidx.compose.foundation.text.input.rememberTextFieldState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Button
import androidx.compose.material3.FilledTonalButton
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.LoadingIndicator
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedSecureTextField
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateMapOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.runtime.snapshotFlow
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.autofill.ContentType
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.contentType
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.unit.dp
import androidx.core.net.toUri
import app.bitrig.swirl.R
import app.bitrig.swirl.engine.CloudField
import app.bitrig.swirl.engine.CloudProvider
import app.bitrig.swirl.engine.EngineException
import app.bitrig.swirl.engine.FtpSecurity
import app.bitrig.swirl.feel.LocalHaptics
import app.bitrig.swirl.store.Tab
import app.bitrig.swirl.system.Folders
import app.bitrig.swirl.system.Links
import app.bitrig.swirl.ui.AppModel
import app.bitrig.swirl.ui.add.MainButton
import app.bitrig.swirl.ui.add.Note
import app.bitrig.swirl.ui.parts.ChoiceRow
import app.bitrig.swirl.ui.parts.Group
import app.bitrig.swirl.ui.parts.PageFrame
import app.bitrig.swirl.ui.parts.Row
import app.bitrig.swirl.ui.parts.example
import app.bitrig.swirl.ui.parts.explanation
import app.bitrig.swirl.ui.parts.readable
import app.bitrig.swirl.ui.parts.title
import kotlinx.coroutines.Job
import kotlinx.coroutines.flow.drop
import kotlinx.coroutines.launch

/**
 * What a service needs to connect, or the details of a saved connection. It's only kept after a file could
 * really be saved there. What's typed here goes to the engine and is never written down by the app.
 */
@Composable
fun ConnectionPage(app: AppModel, isNew: Boolean, name: String, back: () -> Unit) {
  val existing = remember(name) { if (isNew) null else app.swirl.cloud.account(name) }
  val provider = existing?.provider ?: runCatching { CloudProvider.valueOf(name) }.getOrNull() ?: return
  val context = LocalContext.current
  val haptics = LocalHaptics.current
  val scope = rememberCoroutineScope()
  val values = remember {
    mutableStateMapOf<CloudField, String>().apply {
      existing?.shown?.forEach { (key, value) -> runCatching { CloudField.valueOf(key) }.getOrNull()?.takeIf { !it.isCredential }?.let { put(it, value) } }
      if (provider == CloudProvider.ftp && CloudField.security !in this) put(CloudField.security, FtpSecurity.explicitTLS.name)
    }
  }
  var title by remember { mutableStateOf(existing?.name?.takeIf { it != provider.title }.orEmpty()) }
  var connecting by remember { mutableStateOf<Job?>(null) }
  var problem by remember { mutableStateOf<EngineException?>(null) }
  /** The connection that works but can't delete files, which the person should know. */
  var limited by remember { mutableStateOf<String?>(null) }

  // Saved credentials stay as they are unless something new is entered.
  val isComplete = provider.fields.all { !values[it].isNullOrBlank() || provider.isOptional(it) || (existing != null && it.isCredential) } &&
    (provider != CloudProvider.sftp || existing != null || !values[CloudField.password].isNullOrBlank() || !values[CloudField.privateKey].isNullOrBlank())

  fun connect(trustsNewKey: Boolean = false) {
    if (!isComplete || connecting != null) return
    problem = null
    connecting = scope.launch {
      try {
        if (trustsNewKey && existing != null) app.swirl.cloud.trust(existing.id, "")
        val entered = values.filterValues { it.isNotBlank() }.mapValues { if (it.key == CloudField.privateKey) it.value else it.value.trim() }
        val saved = app.swirl.cloud.connect(existing?.id, provider, title.ifBlank { provider.title }.trim(), entered)
        haptics.success()
        provider.fields.filter { it.isCredential }.forEach(values::remove)
        when {
          saved.canDelete == false -> limited = saved.id
          existing != null -> back()
          else -> app.show(Tab.cloud, "cloud/${saved.id}/")
        }
      } catch (e: EngineException) {
        haptics.failure()
        problem = e
      } finally {
        connecting = null
      }
    }
  }

  PageFrame(if (existing == null) stringResource(R.string.add_named, provider.title) else stringResource(R.string.edit_named, existing.name), back = back) { padding ->
    Column(
      Modifier.fillMaxSize().imePadding().verticalScroll(rememberScrollState()).padding(padding).padding(horizontal = 16.dp, vertical = 8.dp), horizontalAlignment = Alignment.CenterHorizontally,
    ) {
      Column(Modifier.readable(), Arrangement.spacedBy(12.dp)) {
        if (existing == null) Row(horizontalArrangement = Arrangement.spacedBy(16.dp)) {
          ProviderIcon(provider, 52.dp)
          Column(Modifier.weight(1f)) {
            Text(stringResource(provider.explanation), color = MaterialTheme.colorScheme.onSurfaceVariant, style = MaterialTheme.typography.bodyMedium)
            provider.guide?.let { link -> TextButton({ Folders.start(context, Intent(Intent.ACTION_VIEW, link.toUri())) }) { Text(stringResource(R.string.show_instructions)) } }
          }
        }
        val isEnabled = connecting == null && limited == null
        OutlinedTextField(
          title, { title = it }, Modifier.fillMaxWidth(), isEnabled, label = { Text(stringResource(R.string.name)) }, placeholder = { Text(provider.title) }, singleLine = true,
          shape = MaterialTheme.shapes.large)
        provider.fields.forEachIndexed { index, field ->
          Field(provider, field, values[field].orEmpty(), existing != null && field.isCredential, isEnabled, index == provider.fields.lastIndex, {
            problem = null
            values[field] = it
          }) { connect() }
        }
        val failure = problem
        when {
          failure != null -> Note(failure.message.orEmpty(), isProblem = true)
          limited != null -> Note(stringResource(R.string.cannot_delete), isWarning = true)
          provider == CloudProvider.ftp && values[CloudField.security] == FtpSecurity.none.name -> Note(stringResource(R.string.ftp_plain), isWarning = true)
          existing != null -> Note(stringResource(R.string.saved_hidden))
        }
        if (failure?.code == "serverChanged" && existing != null) FilledTonalButton({ connect(true) }) { Text(stringResource(R.string.trust_server)) }
        when {
          limited != null -> Button({ app.show(Tab.cloud, "cloud/$limited/") }, Modifier.fillMaxWidth()) { Text(stringResource(R.string.done)) }
          connecting != null -> Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(12.dp)) {
            LoadingIndicator(Modifier.size(44.dp))
            Text(stringResource(R.string.checking_connection), Modifier.weight(1f), style = MaterialTheme.typography.bodyLarge)
            TextButton({ connecting?.cancel() }) { Text(stringResource(R.string.cancel)) }
          }
          else -> MainButton(stringResource(if (existing == null) R.string.connect else R.string.save), R.drawable.ic_check, isComplete) { connect() }
        }
      }
    }
  }
}

@Composable
private fun Field(provider: CloudProvider, field: CloudField, value: String, isKept: Boolean, isEnabled: Boolean, isLast: Boolean, change: (String) -> Unit, done: () -> Unit) {
  val label = stringResource(provider.title(field))
  // The same dots for every length, so they give nothing away.
  val hint = if (isKept) "••••••••••••" else if (provider.isOptional(field) && field != CloudField.port) stringResource(R.string.optional) else provider.example(field)
  when (field) {
    CloudField.security -> Group {
      row {
        ChoiceRow(
          label, FtpSecurity.entries, FtpSecurity.entries.firstOrNull { it.name == value } ?: FtpSecurity.explicitTLS,
          {
            stringResource(when (it) {
              FtpSecurity.explicitTLS -> R.string.tls_explicit
              FtpSecurity.implicitTLS -> R.string.tls_implicit
              FtpSecurity.none -> R.string.none
            })
          }, isEnabled = isEnabled) { change(it.name) }
      }
    }
    CloudField.privateKey -> PrivateKeyField(label, value, hint, isEnabled, change)
    else -> if (field.isSecret) SecretField(label, value, hint, isEnabled, isLast, field == CloudField.password, change, done) else OutlinedTextField(
      value, change,
      // The phone's password manager can fill these in.
      Modifier.fillMaxWidth().semantics { if (field == CloudField.username) contentType = ContentType.Username },
      isEnabled, label = { Text(label) }, placeholder = { Text(hint) }, singleLine = true, shape = MaterialTheme.shapes.large,
      keyboardOptions = KeyboardOptions(
        autoCorrectEnabled = false,
        keyboardType = when {
          field == CloudField.port -> KeyboardType.Number
          field == CloudField.userEmail -> KeyboardType.Email
          else -> KeyboardType.Ascii
        },
        imeAction = if (isLast) ImeAction.Done else ImeAction.Next),
      keyboardActions = if (isLast) KeyboardActions(onDone = { done() }) else KeyboardActions.Default)
  }
}

/** Hidden while it's typed, unless the person wants to see it. */
@Composable
private fun SecretField(label: String, value: String, hint: String, isEnabled: Boolean, isLast: Boolean, isPassword: Boolean, change: (String) -> Unit, done: () -> Unit) {
  val state = rememberTextFieldState(value)
  var isShown by remember { mutableStateOf(false) }
  LaunchedEffect(state) { snapshotFlow { state.text.toString() }.drop(1).collect(change) }
  // Emptied once it's saved.
  LaunchedEffect(value) { if (value.isEmpty() && state.text.isNotEmpty()) state.clearText() }
  OutlinedSecureTextField(
    state, Modifier.fillMaxWidth().semantics { if (isPassword) contentType = ContentType.Password }, isEnabled, label = { Text(label) }, placeholder = { Text(hint) },
    trailingIcon = if (value.isEmpty()) null else {
      {
        IconButton({ isShown = !isShown }) {
          Icon(painterResource(if (isShown) R.drawable.ic_visibility_off else R.drawable.ic_visibility), stringResource(if (isShown) R.string.hide_password else R.string.show_password))
        }
      }
    },
    textObfuscationMode = if (isShown) TextObfuscationMode.Visible else TextObfuscationMode.RevealLastTyped,
    keyboardOptions = KeyboardOptions(autoCorrectEnabled = false, keyboardType = KeyboardType.Password, imeAction = if (isLast) ImeAction.Done else ImeAction.Next),
    onKeyboardAction = { perform -> if (isLast) done() else perform() }, shape = MaterialTheme.shapes.large)
}

@Composable
private fun PrivateKeyField(label: String, value: String, hint: String, isEnabled: Boolean, change: (String) -> Unit) {
  val context = LocalContext.current
  var isWrong by remember { mutableStateOf(false) }
  fun use(text: String?) {
    isWrong = text == null || "PRIVATE KEY" !in text
    if (text != null && !isWrong) change(text)
  }
  val pick = rememberLauncherForActivityResult(ActivityResultContracts.OpenDocument()) { uri ->
    if (uri != null) use(runCatching { context.contentResolver.openInputStream(uri)?.use { it.readBytes().decodeToString() } }.getOrNull())
  }
  Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
    Group { row { Row(label, detail = if (value.isEmpty()) hint else stringResource(R.string.key_added), icon = R.drawable.ic_key) } }
    Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
      FilledTonalButton({ pick.launch(arrayOf("*/*")) }, enabled = isEnabled) { Text(stringResource(R.string.choose_file)) }
      FilledTonalButton({ use(Links.clipboard(context)) }, enabled = isEnabled) { Text(stringResource(R.string.paste)) }
    }
    if (isWrong) Note(stringResource(R.string.not_a_key), isProblem = true)
  }
}
