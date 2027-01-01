package app.bitrig.swirl.ui.cloud

import android.Manifest
import android.content.Intent
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.ScrollState
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.RowScope
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.text.BasicSecureTextField
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.text.input.TextFieldState
import androidx.compose.foundation.text.input.TextObfuscationMode
import androidx.compose.foundation.text.input.clearText
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedSecureTextField
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateMapOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.runtime.snapshotFlow
import androidx.compose.runtime.withFrameNanos
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.autofill.ContentType
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentType
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import androidx.core.net.toUri
import app.bitrig.swirl.R
import app.bitrig.swirl.engine.CloudAccount
import app.bitrig.swirl.engine.CloudField
import app.bitrig.swirl.engine.CloudProvider
import app.bitrig.swirl.engine.EngineException
import app.bitrig.swirl.engine.FtpSecurity
import app.bitrig.swirl.engine.SmbSecurity
import app.bitrig.swirl.engine.remote.RemoteRight
import app.bitrig.swirl.feel.Haptics
import app.bitrig.swirl.feel.LocalHaptics
import app.bitrig.swirl.store.Swirl
import app.bitrig.swirl.store.Tab
import app.bitrig.swirl.system.Folders
import app.bitrig.swirl.system.Links
import app.bitrig.swirl.system.LocalNetwork
import app.bitrig.swirl.system.readUpTo
import app.bitrig.swirl.ui.AppModel
import app.bitrig.swirl.ui.add.HintBox
import app.bitrig.swirl.ui.add.MainButton
import app.bitrig.swirl.ui.add.MenuItem
import app.bitrig.swirl.ui.add.MenuRow
import app.bitrig.swirl.ui.add.Note
import app.bitrig.swirl.ui.add.PlainField
import app.bitrig.swirl.ui.add.takes
import app.bitrig.swirl.ui.parts.AlertDialog
import app.bitrig.swirl.ui.parts.Button
import app.bitrig.swirl.ui.parts.ChoiceRow
import app.bitrig.swirl.ui.parts.FilledTonalButton
import app.bitrig.swirl.ui.parts.Group
import app.bitrig.swirl.ui.parts.IconButton
import app.bitrig.swirl.ui.parts.LoadingIndicator
import app.bitrig.swirl.ui.parts.LocalFloatingSpace
import app.bitrig.swirl.ui.parts.OutlinedTextField
import app.bitrig.swirl.ui.parts.PageFrame
import app.bitrig.swirl.ui.parts.Row
import app.bitrig.swirl.ui.parts.TextButton
import app.bitrig.swirl.ui.parts.example
import app.bitrig.swirl.ui.parts.explanation
import app.bitrig.swirl.ui.parts.hasLargeText
import app.bitrig.swirl.ui.parts.paper
import app.bitrig.swirl.ui.parts.readable
import app.bitrig.swirl.ui.parts.title
import app.bitrig.swirl.ui.theme.isMaterial
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.flow.drop
import kotlinx.coroutines.launch

/** What's typed for a connection, and what became of it. */
private class ConnectionDraft(val existing: CloudAccount?, val provider: CloudProvider, private val app: AppModel, private val scope: CoroutineScope, private val haptics: Haptics, private val back: () -> Unit) {
  val values = mutableStateMapOf<CloudField, String>().apply {
    existing?.shown?.forEach { (key, value) -> runCatching { CloudField.valueOf(key) }.getOrNull()?.takeIf { !it.isCredential }?.let { put(it, value) } }
    if (provider == CloudProvider.ftp && CloudField.security !in this) put(CloudField.security, FtpSecurity.explicitTLS.name)
    if (provider == CloudProvider.smb && CloudField.security !in this) put(CloudField.security, SmbSecurity.automatic.name)
  }
  var title by mutableStateOf(existing?.name?.takeIf { it != provider.title }.orEmpty())
  /** Encrypting its files before they're uploaded: see EncryptionGroup.kt. */
  val encryption = EncryptionDraft(existing?.encryption)
  /** An SFTP connection's key on this phone, certificate, authorities and server in between: see SecureShellGroup.kt. */
  val shell = SshDraft(existing?.ssh)
  var connecting by mutableStateOf<Job?>(null)
    private set
  var problem by mutableStateOf<EngineException?>(null)
    private set
  /** The connection that works but can't delete files, which the person should know. */
  var limited by mutableStateOf<String?>(null)
    private set

  // Saved credentials stay as they are unless something new is entered.
  val isComplete
    get() = encryption.problem == null && (provider.fields.all { !values[it].isNullOrBlank() || provider.isOptional(it) || (existing != null && it.isCredential) || (isGuest && it == CloudField.username) } &&
      (provider != CloudProvider.sftp || existing != null || !values[CloudField.password].isNullOrBlank() || !values[CloudField.privateKey].isNullOrBlank() || shell.hasDeviceKey))
  val isEnabled get() = connecting == null && limited == null
  /** A guest share, where nothing can be signed or encrypted and no user name is needed. */
  val isGuest get() = provider == CloudProvider.smb && values[CloudField.security] == SmbSecurity.guest.name
  val isUnencrypted
    get() = provider == CloudProvider.ftp && values[CloudField.security] == FtpSecurity.none.name ||
      provider == CloudProvider.webdav && values[CloudField.host].orEmpty().trim().lowercase().startsWith("http://")
  /** Whether to offer trusting a server that's new, or whose key isn't the one it had before. */
  val canTrust get() = isNewServer || problem?.code == "serverChanged" && existing != null
  /** A server's key waits for the person's yes: it's new, it changed, or what they typed wasn't its fingerprint. */
  val isNewServer get() = problem?.detail != null && problem?.code in setOf("unknownServer", "serverKeyChanged", "wrongFingerprint")
  /** The fingerprint the person was given, to compare with the one shown. */
  var typed by mutableStateOf("")

  fun isKept(field: CloudField) = existing != null && field.isCredential

  /** The name of the server that's shown, when this phone may only look at its connections: changing them needs the right to manage there. */
  val lookOnlyOn: String?
    get() = app.swirl.remote.chosenServer?.takeIf { it.rights < RemoteRight.manage }?.name

  fun set(field: CloudField, value: String) {
    problem = null
    values[field] = value
  }

  /** Has Android ask whether Swirl may reach servers nearby, and connects after that. */
  var askForNetwork: (() -> Unit)? = null

  /** Asks before the password goes to an FTP server without encryption, the first time for each server. */
  var isAskingPlain by mutableStateOf(false)
  private var plainAllowed: String? = null
  private val server get() = values[CloudField.host].orEmpty().trim() + ":" + values[CloudField.port].orEmpty().trim()
  /** A saved connection that already went to this server without encryption isn't asked about again. */
  private val asksBeforePlain
    get() = provider == CloudProvider.ftp && isUnencrypted && existing?.shown?.let {
      it[CloudField.security.name] == FtpSecurity.none.name && it[CloudField.host.name].orEmpty().trim() + ":" + it[CloudField.port.name].orEmpty().trim() == server
    } != true

  fun allowPlain() {
    isAskingPlain = false
    plainAllowed = server
    connect()
  }

  fun connect(trusts: Boolean = false) {
    if (!isComplete || connecting != null || lookOnlyOn != null) return
    // The password only goes without encryption once the person said so.
    if (asksBeforePlain && plainAllowed != server) {
      isAskingPlain = true
      return
    }
    // Once is enough. If the answer is no, the server doesn't answer, unless it's on another network after all. A server that's
    // shown connects by itself, so this phone's own network doesn't matter.
    askForNetwork?.takeIf { app.swirl.remote.chosenServer == null && LocalNetwork.has(values[CloudField.host].orEmpty()) }?.let {
      askForNetwork = null
      return it()
    }
    // What the person typed, or the fingerprint shown when they compared it by eye. "" asks for the key of one that changed.
    val shown = problem?.detail
    val key = if (trusts) typed.trim().ifEmpty { shown.orEmpty() } else null
    problem = null
    connecting = scope.launch {
      try {
        val entered = values.filterValues { it.isNotBlank() }.mapValues { if (it.key == CloudField.privateKey) it.value else it.value.trim() }
        val saved = app.swirl.cloud.connect(existing?.id, provider, title.ifBlank { provider.title }.trim(), entered, key, encryption.arguments, shell.arguments)
        haptics.success()
        provider.fields.filter { it.isCredential }.forEach(values::remove)
        encryption.clearTyped()
        shell.saved()
        shell.clearTyped()
        when {
          saved.canDelete == false -> limited = saved.id
          existing != null -> back()
          else -> show(saved.id)
        }
      } catch (e: EngineException) {
        // What was typed stays while it's about the same key, so it can be corrected.
        if (e.detail != shown) typed = ""
        if (e.detail == null) haptics.failure()
        problem = e
      } finally {
        connecting = null
      }
    }
  }

  fun cancel() { connecting?.cancel() }
  fun show(id: String) = app.show(Tab.cloud, "cloud/$id/")
}

/**
 * What a service needs to connect, or the details of a saved connection. It's only kept after a file could
 * really be saved there. What's typed here goes to the engine and is never written down by the app.
 */
@Composable
fun ConnectionPage(app: AppModel, isNew: Boolean, name: String, back: () -> Unit) {
  val existing = remember(name) { if (isNew) null else app.swirl.cloud.account(name) }
  // A retired connection has no form: as in the list, it says why and can only be removed.
  if (existing != null && existing.isRetired) return RetiredConnectionPage(app, existing, back)
  val provider = (existing?.provider ?: runCatching { CloudProvider.valueOf(name) }.getOrNull())?.takeIf { it != CloudProvider.retired } ?: return
  val haptics = LocalHaptics.current
  val scope = rememberCoroutineScope()
  val draft = remember { ConnectionDraft(existing, provider, app, scope, haptics, back) }
  val context = LocalContext.current
  val network = rememberLauncherForActivityResult(ActivityResultContracts.RequestPermission()) { draft.connect() }
  // Only Android 17 and later ask for the local network. Everywhere else it is always allowed.
  LaunchedEffect(draft) { if (!LocalNetwork.isAllowed(context)) draft.askForNetwork = { network.launch(Manifest.permission.ACCESS_LOCAL_NETWORK) } }
  PlainConsent(draft)
  if (!isMaterial) return AppleConnectionPage(draft, back)

  PageFrame(if (existing == null) stringResource(R.string.add_named, provider.title) else stringResource(R.string.edit_named, existing.name), back = back) { padding ->
    Column(
      Modifier.fillMaxSize().imePadding().verticalScroll(rememberNewsScroll(draft)).padding(padding).padding(bottom = LocalFloatingSpace.current).padding(horizontal = 16.dp, vertical = 8.dp), horizontalAlignment = Alignment.CenterHorizontally,
    ) {
      Column(Modifier.readable(), Arrangement.spacedBy(12.dp)) {
        if (existing == null) Row(horizontalArrangement = Arrangement.spacedBy(16.dp)) {
          ProviderIcon(provider, 52.dp)
          Column(Modifier.weight(1f)) {
            Text(stringResource(provider.explanation), color = MaterialTheme.colorScheme.onSurfaceVariant, style = MaterialTheme.typography.bodyMedium)
            Instructions(provider) { Text(stringResource(R.string.show_instructions)) }
          }
        }
        OutlinedTextField(
          draft.title, { draft.title = it }, Modifier.fillMaxWidth(), draft.isEnabled, label = { Text(stringResource(R.string.name)) }, placeholder = { Text(provider.title) }, singleLine = true,
          shape = MaterialTheme.shapes.large)
        provider.fields.forEachIndexed { index, field ->
          Field(provider, field, draft.values[field].orEmpty(), draft.isKept(field), draft.isEnabled, index == provider.fields.lastIndex, { draft.set(field, it) }) { draft.connect() }
        }
        EncryptionGroup(draft.encryption, draft.isEnabled)
        if (provider == CloudProvider.sftp) SecureShellGroup(draft.shell, app.swirl, draft.isEnabled)
        val failure = draft.problem
        val fingerprint = failure?.detail
        val lookOnly = draft.lookOnlyOn
        when {
          lookOnly != null -> Note(stringResource(R.string.server_connections_look_only, lookOnly.ifBlank { stringResource(R.string.unknown) }), isWarning = true)
          failure != null && fingerprint != null && draft.isNewServer -> ServerKeyCheck(failure.message.orEmpty(), fingerprint, draft.typed, { draft.typed = it }, draft.isEnabled)
          failure != null -> Note(failure.message.orEmpty(), isProblem = !draft.isNewServer, isWarning = draft.isNewServer)
          draft.limited != null -> Note(stringResource(R.string.cannot_delete), isWarning = true)
          draft.isGuest -> Note(stringResource(R.string.smb_guest_warning), isWarning = true)
          draft.isUnencrypted -> Note(stringResource(R.string.ftp_plain), isWarning = true)
          existing != null -> Note(stringResource(R.string.saved_hidden))
        }
        if (draft.canTrust) FilledTonalButton({ draft.connect(true) }) { Text(stringResource(R.string.trust_server)) }
        val limited = draft.limited
        when {
          limited != null -> Button({ draft.show(limited) }, Modifier.fillMaxWidth()) { Text(stringResource(R.string.done)) }
          draft.connecting != null -> Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(12.dp)) {
            LoadingIndicator(Modifier.size(44.dp))
            Text(stringResource(R.string.checking_connection), Modifier.weight(1f), style = MaterialTheme.typography.bodyLarge)
            TextButton(draft::cancel) { Text(stringResource(R.string.cancel)) }
          }
          else -> MainButton(stringResource(if (existing == null) R.string.connect else R.string.save), R.drawable.ic_check, draft.isComplete && lookOnly == null) { draft.connect() }
        }
      }
    }
  }
}

/** Goes to the end when there's something to read, which is below everything else and could be out of sight. */
@Composable
private fun rememberNewsScroll(draft: ConnectionDraft): ScrollState {
  val scroll = rememberScrollState()
  LaunchedEffect(draft.problem, draft.limited) {
    if (draft.problem == null && draft.limited == null) return@LaunchedEffect
    // The page only knows how long it is once that has been laid out.
    repeat(2) { withFrameNanos {} }
    scroll.animateScrollTo(scroll.maxValue)
  }
  return scroll
}

/** Where the service explains how to get its keys, if it does. */
@Composable
private fun Instructions(provider: CloudProvider, words: @Composable RowScope.() -> Unit) {
  val context = LocalContext.current
  provider.guide?.let { link -> TextButton({ Folders.start(context, Intent(Intent.ACTION_VIEW, link.toUri())) }, content = words) }
}

/** A connection of a service Swirl no longer works with, opened to be changed: as its card in the list, why, and Remove only. */
@Composable
private fun RetiredConnectionPage(app: AppModel, account: CloudAccount, back: () -> Unit) {
  PageFrame(account.name, back = back) { padding ->
    Column(
      Modifier.fillMaxSize().verticalScroll(rememberScrollState()).padding(padding).padding(bottom = LocalFloatingSpace.current).padding(horizontal = 16.dp, vertical = 8.dp),
      horizontalAlignment = Alignment.CenterHorizontally,
    ) {
      Row(Modifier.readable().paper().padding(start = 16.dp, end = 6.dp, top = 16.dp, bottom = 16.dp), Arrangement.spacedBy(12.dp), Alignment.CenterVertically) {
        ProviderIcon(account.provider, 46.dp)
        Text(account.retired.orEmpty(), Modifier.weight(1f), MaterialTheme.colorScheme.onSurfaceVariant, style = MaterialTheme.typography.bodyMedium)
        // Once it's removed, there's nothing left to show here.
        Box(Modifier.takes(46.dp)) { ConnectionMenu(app, account, removed = back) }
      }
    }
  }
}

/** In Swirl's own look: the service, a form with every field as a row, and the button at the bottom, over the keyboard. */
@Composable
private fun AppleConnectionPage(draft: ConnectionDraft, back: () -> Unit) {
  val provider = draft.provider
  val isNew = draft.existing == null
  // The name is large under the logo, so it isn't in the row above as well.
  PageFrame("", back = back) { padding ->
    // Its padding includes the keyboard. Without one, the bars are over the page.
    Column(Modifier.fillMaxSize().padding(padding).padding(bottom = LocalFloatingSpace.current), horizontalAlignment = Alignment.CenterHorizontally) {
      Column(Modifier.weight(1f).verticalScroll(rememberNewsScroll(draft)).padding(horizontal = 16.dp).padding(bottom = 16.dp).readable(), Arrangement.spacedBy(16.dp)) {
        Column(Modifier.fillMaxWidth().padding(horizontal = 16.dp), horizontalAlignment = Alignment.CenterHorizontally) {
          ProviderIcon(provider, 72.dp)
          Text(
            draft.existing?.name ?: provider.title, Modifier.padding(top = 12.dp).semantics { heading() }, style = MaterialTheme.typography.headlineSmallEmphasized, textAlign = TextAlign.Center)
          if (isNew) {
            Text(
              stringResource(provider.explanation), Modifier.padding(top = 12.dp), MaterialTheme.colorScheme.onSurfaceVariant,
              textAlign = TextAlign.Center, style = MaterialTheme.typography.bodyMedium)
            Box(Modifier.takes(28.dp)) { Instructions(provider) { Text(stringResource(R.string.show_instructions), style = MaterialTheme.typography.labelLarge) } }
          }
        }
        var isWrongKey by remember { mutableStateOf(false) }
        Column(verticalArrangement = Arrangement.spacedBy(12.dp)) {
          Group(Modifier.alpha(if (draft.isEnabled) 1f else 0.6f)) {
            row {
              val label = stringResource(R.string.name)
              FormRow(label) { modifier ->
                PlainField(draft.title, { draft.title = it }, label, modifier, provider.title, draft.isEnabled, isAtEnd = !hasLargeText, keyboardOptions = KeyboardOptions(imeAction = ImeAction.Next))
              }
            }
            provider.fields.forEachIndexed { index, field ->
              row {
                AppleField(provider, field, draft.values[field].orEmpty(), draft.isKept(field), draft.isEnabled, index == provider.fields.lastIndex, { isWrongKey = it }, { draft.set(field, it) }) { draft.connect() }
              }
            }
          }
          EncryptionGroup(draft.encryption, draft.isEnabled)
          if (provider == CloudProvider.sftp) SecureShellGroup(draft.shell, Swirl.get(LocalContext.current), draft.isEnabled)
          val failure = draft.problem
          val fingerprint = failure?.detail
          val lookOnly = draft.lookOnlyOn
          when {
            lookOnly != null -> Note(stringResource(R.string.server_connections_look_only, lookOnly.ifBlank { stringResource(R.string.unknown) }), isWarning = true)
            failure != null && fingerprint != null && draft.isNewServer -> ServerKeyCheck(failure.message.orEmpty(), fingerprint, draft.typed, { draft.typed = it }, draft.isEnabled)
            failure != null -> Note(failure.message.orEmpty(), isProblem = !draft.isNewServer, isWarning = draft.isNewServer)
            isWrongKey -> Note(stringResource(R.string.not_a_key), isProblem = true)
            draft.limited != null -> Note(stringResource(R.string.cannot_delete), isWarning = true)
            draft.isGuest -> Note(stringResource(R.string.smb_guest_warning), isWarning = true)
            draft.isUnencrypted -> Note(stringResource(R.string.ftp_plain), isWarning = true)
            !isNew -> Row(Modifier.padding(horizontal = 20.dp), Arrangement.spacedBy(8.dp)) {
              Icon(painterResource(R.drawable.ic_shield), null, Modifier.size(18.dp), MaterialTheme.colorScheme.onSurfaceVariant)
              Text(stringResource(R.string.saved_hidden), color = MaterialTheme.colorScheme.onSurfaceVariant, style = MaterialTheme.typography.bodySmall)
            }
          }
          if (draft.canTrust) Box(Modifier.padding(horizontal = 20.dp)) { FilledTonalButton({ draft.connect(true) }) { Text(stringResource(R.string.trust_server)) } }
        }
      }
      Column(Modifier.padding(horizontal = 16.dp).padding(top = 8.dp, bottom = 12.dp).readable()) {
        val limited = draft.limited
        when {
          limited != null -> MainButton(stringResource(R.string.done), R.drawable.ic_check, appleIcon = R.drawable.ic_check) { draft.show(limited) }
          draft.connecting != null -> Row(
            Modifier.fillMaxWidth().paper(CircleShape).heightIn(min = 56.dp).padding(start = 20.dp, end = 12.dp), Arrangement.spacedBy(12.dp), Alignment.CenterVertically) {
            LoadingIndicator(Modifier.size(26.dp))
            Text(stringResource(R.string.checking_connection), Modifier.weight(1f), style = MaterialTheme.typography.bodyLarge)
            TextButton(draft::cancel) { Text(stringResource(R.string.cancel)) }
          }
          else -> MainButton(stringResource(if (isNew) R.string.connect else R.string.save), R.drawable.ic_check, draft.isComplete && draft.lookOnlyOn == null) { draft.connect() }
        }
      }
    }
  }
}

/** A field with its name at the start and what's typed at the end, or below the name in large text. */
@Composable
internal fun FormRow(label: String, field: @Composable (Modifier) -> Unit) {
  // The field says its name itself.
  val name = @Composable { Text(label, Modifier.clearAndSetSemantics {}, style = MaterialTheme.typography.bodyLarge) }
  if (hasLargeText) Column(Modifier.fillMaxWidth().padding(horizontal = 20.dp, vertical = 10.dp)) {
    name()
    field(Modifier.fillMaxWidth().heightIn(min = 48.dp))
  } else Row(Modifier.fillMaxWidth().padding(horizontal = 20.dp), Arrangement.spacedBy(16.dp), Alignment.CenterVertically) {
    name()
    field(Modifier.weight(1f).heightIn(min = 54.dp))
  }
}

@Composable
private fun AppleField(
  provider: CloudProvider, field: CloudField, value: String, isKept: Boolean, isEnabled: Boolean, isLast: Boolean, foundWrongKey: (Boolean) -> Unit, change: (String) -> Unit, done: () -> Unit,
) {
  val label = stringResource(provider.title(field))
  val hint = hint(provider, field, isKept)
  when {
    field == CloudField.security && provider == CloudProvider.smb -> SmbSecurityRow(label, value, isEnabled, change)
    field == CloudField.security -> SecurityRow(label, value, isEnabled, change)
    field == CloudField.privateKey -> {
      val source = rememberKeySource(foundWrongKey, change)
      MenuRow(label, {
        Text(if (value.isEmpty()) hint else stringResource(R.string.key_added), style = MaterialTheme.typography.bodyLarge)
      }, isEnabled = isEnabled, color = MaterialTheme.colorScheme.primary) { close ->
        MenuItem(R.drawable.ic_line_file, stringResource(R.string.choose_file)) {
          close()
          source.pick()
        }
        MenuItem(R.drawable.ic_paste, stringResource(R.string.paste)) {
          close()
          source.paste()
        }
      }
    }
    field.isSecret -> FormRow(label) { modifier ->
      val state = rememberSecret(value, change)
      val style = MaterialTheme.typography.bodyLarge
      val isAtEnd = !hasLargeText
      BasicSecureTextField(
        state, modifier.semantics { if (field == CloudField.password) contentType = ContentType.Password }, isEnabled, textStyle = style.copy(color = MaterialTheme.colorScheme.onSurface, textAlign = if (isAtEnd) TextAlign.End else TextAlign.Start),
        keyboardOptions = keyboard(field, isLast), onKeyboardAction = { perform -> if (isLast) done() else perform() }, cursorBrush = SolidColor(MaterialTheme.colorScheme.primary),
        decorator = { content -> HintBox(state.text.isEmpty(), label, hint, MaterialTheme.colorScheme.outline, style, isAtEnd, content = content) })
    }
    else -> FormRow(label) { modifier ->
      PlainField(
        value, change, label, modifier.semantics { if (field == CloudField.username) contentType = ContentType.Username }, hint, isEnabled, isAtEnd = !hasLargeText, keyboardOptions = keyboard(field, isLast),
        done = if (isLast) done else null)
    }
  }
}

/** The same dots for every length, so they give nothing away. */
@Composable
private fun hint(provider: CloudProvider, field: CloudField, isKept: Boolean) =
  if (isKept) "••••••••••••" else if (provider.isOptional(field) && field != CloudField.port) stringResource(R.string.optional) else provider.example(field)

private fun keyboard(field: CloudField, isLast: Boolean) = KeyboardOptions(
  autoCorrectEnabled = false,
  keyboardType = when {
    field.isSecret -> KeyboardType.Password
    field == CloudField.port -> KeyboardType.Number
    else -> KeyboardType.Ascii
  },
  imeAction = if (isLast) ImeAction.Done else ImeAction.Next)

@Composable
private fun SecurityRow(label: String, value: String, isEnabled: Boolean, change: (String) -> Unit) = ChoiceRow(
  label, FtpSecurity.entries, FtpSecurity.entries.firstOrNull { it.name == value } ?: FtpSecurity.explicitTLS,
  {
    stringResource(when (it) {
      FtpSecurity.explicitTLS -> R.string.tls_explicit
      FtpSecurity.implicitTLS -> R.string.tls_implicit
      FtpSecurity.none -> R.string.none
    })
  }, isEnabled = isEnabled) { change(it.name) }

@Composable
private fun Field(provider: CloudProvider, field: CloudField, value: String, isKept: Boolean, isEnabled: Boolean, isLast: Boolean, change: (String) -> Unit, done: () -> Unit) {
  val label = stringResource(provider.title(field))
  val hint = hint(provider, field, isKept)
  when (field) {
    CloudField.security -> Group { row { if (provider == CloudProvider.smb) SmbSecurityRow(label, value, isEnabled, change) else SecurityRow(label, value, isEnabled, change) } }
    CloudField.privateKey -> PrivateKeyField(label, value, hint, isEnabled, change)
    else -> if (field.isSecret) SecretField(label, value, hint, isEnabled, isLast, field == CloudField.password, change, done) else OutlinedTextField(
      value, change,
      // The phone's password manager can fill these in.
      Modifier.fillMaxWidth().semantics { if (field == CloudField.username) contentType = ContentType.Username },
      isEnabled, label = { Text(label) }, placeholder = { Text(hint) }, singleLine = true, shape = MaterialTheme.shapes.large,
      keyboardOptions = keyboard(field, isLast),
      keyboardActions = if (isLast) KeyboardActions(onDone = { done() }) else KeyboardActions.Default)
  }
}

/** Holds something secret while it's typed. It isn't kept when Android closes the app, which would write it down. */
@Composable
internal fun rememberSecret(value: String, change: (String) -> Unit): TextFieldState {
  val state = remember { TextFieldState(value) }
  val changed by rememberUpdatedState(change)
  LaunchedEffect(state) { snapshotFlow { state.text.toString() }.drop(1).collect { changed(it) } }
  // Emptied once it's saved.
  LaunchedEffect(value) { if (value.isEmpty() && state.text.isNotEmpty()) state.clearText() }
  return state
}

/** Hidden while it's typed, unless the person wants to see it. */
@Composable
internal fun SecretField(label: String, value: String, hint: String, isEnabled: Boolean, isLast: Boolean, isPassword: Boolean, change: (String) -> Unit, done: () -> Unit) {
  val state = rememberSecret(value, change)
  var isShown by remember { mutableStateOf(false) }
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

/** Where a private key can come from. */
private class KeySource(val pick: () -> Unit, val paste: () -> Unit)

@Composable
private fun rememberKeySource(foundWrong: (Boolean) -> Unit, change: (String) -> Unit): KeySource {
  val context = LocalContext.current
  fun use(text: String?) {
    val isWrong = text == null || "PRIVATE KEY" !in text
    foundWrong(isWrong)
    if (text != null && !isWrong) change(text)
  }
  val pick = rememberLauncherForActivityResult(ActivityResultContracts.OpenDocument()) { uri ->
    if (uri != null) use(runCatching { context.contentResolver.openInputStream(uri)?.use { it.readUpTo(1 shl 20).decodeToString() } }.getOrNull())
  }
  return KeySource({ pick.launch(arrayOf("*/*")) }) { use(Links.clipboard(context)) }
}

@Composable
private fun PrivateKeyField(label: String, value: String, hint: String, isEnabled: Boolean, change: (String) -> Unit) {
  var isWrong by remember { mutableStateOf(false) }
  val source = rememberKeySource({ isWrong = it }, change)
  Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
    Group { row { Row(label, detail = if (value.isEmpty()) hint else stringResource(R.string.key_added), icon = R.drawable.ic_key) } }
    Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
      FilledTonalButton(source.pick, enabled = isEnabled) { Text(stringResource(R.string.choose_file)) }
      FilledTonalButton(source.paste, enabled = isEnabled) { Text(stringResource(R.string.paste)) }
    }
    if (isWrong) Note(stringResource(R.string.not_a_key), isProblem = true)
  }
}

/** Before a password goes to an FTP server without encryption for the first time. */
@Composable
private fun PlainConsent(draft: ConnectionDraft) {
  if (!draft.isAskingPlain) return
  AlertDialog(
    { draft.isAskingPlain = false },
    { TextButton(draft::allowPlain) { Text(stringResource(R.string.ftp_plain_connect), color = MaterialTheme.colorScheme.error) } },
    dismissButton = { TextButton({ draft.isAskingPlain = false }) { Text(stringResource(R.string.cancel)) } },
    icon = { Icon(painterResource(R.drawable.ic_lock_open), null) },
    title = { Text(stringResource(R.string.ftp_plain_title)) },
    text = { Text(stringResource(R.string.ftp_plain)) },
  )
}
