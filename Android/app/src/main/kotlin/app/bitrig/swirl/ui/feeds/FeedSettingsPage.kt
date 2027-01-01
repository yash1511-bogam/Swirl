package app.bitrig.swirl.ui.feeds

import android.content.Intent
import android.text.format.DateFormat
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.text.BasicSecureTextField
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.text.input.TextFieldState
import androidx.compose.foundation.text.input.TextObfuscationMode
import androidx.compose.foundation.text.input.clearText
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedSecureTextField
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.autofill.ContentType
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentType
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import androidx.core.net.toUri
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import app.bitrig.swirl.R
import app.bitrig.swirl.engine.Feed
import app.bitrig.swirl.feel.LocalHaptics
import app.bitrig.swirl.system.Folders
import app.bitrig.swirl.system.Format
import app.bitrig.swirl.ui.AppModel
import app.bitrig.swirl.ui.add.HintBox
import app.bitrig.swirl.ui.add.Note
import app.bitrig.swirl.ui.parts.ActionIcon
import app.bitrig.swirl.ui.parts.AlertDialog
import app.bitrig.swirl.ui.parts.Button
import app.bitrig.swirl.ui.parts.ChoiceRow
import app.bitrig.swirl.ui.parts.Empty
import app.bitrig.swirl.ui.parts.Group
import app.bitrig.swirl.ui.parts.InfoRow
import app.bitrig.swirl.ui.parts.LinkRow
import app.bitrig.swirl.ui.parts.LocalMayChange
import app.bitrig.swirl.ui.parts.LoadingIndicator
import app.bitrig.swirl.ui.parts.OutlinedButton
import app.bitrig.swirl.ui.parts.Row
import app.bitrig.swirl.ui.parts.TextButton
import app.bitrig.swirl.ui.parts.hasLargeText
import app.bitrig.swirl.ui.parts.readable
import app.bitrig.swirl.ui.theme.LocalStatusColors
import app.bitrig.swirl.ui.theme.isMaterial
import java.util.Date
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.launch

/** One feed's settings: where it is, how often Swirl looks at it, and its login, which goes to the engine's encrypted store. */
@Composable
fun FeedSettingsPage(app: AppModel, id: String, back: () -> Unit) {
  val state by app.swirl.feeds.state.collectAsStateWithLifecycle()
  val feed = state.feeds.firstOrNull { it.id == id }
  var isLeaving by remember { mutableStateOf(false) }
  val rights = feedRights(app)
  val lookOnly = lookOnlyFeedWords(app, rights)
  FeedListPage(feed?.title?.ifBlank { null } ?: stringResource(R.string.feed_settings_title), back, rights) {
    if (feed == null) {
      item("gone") { Empty(stringResource(R.string.feed_removed), "", icon = R.drawable.ic_rss) }
      return@FeedListPage
    }
    lookOnlyFeedNote(lookOnly, Modifier.readable())
    item("about") { AboutGroup(app, feed) }
    item("looks") { LooksGroup(app, feed, state.isRefreshing, rights.marks) }
    item("login") { LoginGroup(app, feed) }
    item("leave") {
      Group(Modifier.readable()) {
        row { LinkRow(stringResource(R.string.unsubscribe), icon = R.drawable.ic_delete, isEnabled = rights.changes, iconColor = MaterialTheme.colorScheme.error) { isLeaving = true } }
      }
    }
  }
  if (isLeaving && feed != null) {
    val haptics = LocalHaptics.current
    LaunchedEffect(Unit) { haptics.warning() }
    AlertDialog(
      { isLeaving = false },
      {
        TextButton({
          isLeaving = false
          app.swirl.feeds.remove(feed.id)
          back()
        }) { Text(stringResource(R.string.unsubscribe), color = MaterialTheme.colorScheme.error) }
      },
      dismissButton = { TextButton({ isLeaving = false }) { Text(stringResource(R.string.cancel)) } },
      title = { Text(stringResource(R.string.unsubscribe_title, feed.title)) }, text = { Text(stringResource(R.string.feed_unsubscribe_note)) })
  }
}

/** Its address without a login in it, which is never shown or copied. */
private fun shown(url: String): String = runCatching {
  val uri = url.toUri()
  if (uri.userInfo.isNullOrEmpty()) url else uri.buildUpon().encodedAuthority(uri.encodedAuthority?.substringAfterLast('@')).build().toString()
}.getOrDefault(url)

@Composable
private fun AboutGroup(app: AppModel, feed: Feed) {
  val context = LocalContext.current
  val address = shown(feed.url)
  Group(Modifier.readable()) {
    row { InfoRow(stringResource(R.string.name), feed.title) }
    row {
      Row(stringResource(R.string.address), detail = address, icon = R.drawable.ic_link) {
        ActionIcon(R.drawable.ic_copy, stringResource(R.string.feed_copy_address)) { app.copy(address) }
      }
    }
    feed.homepage?.let { page ->
      row { LinkRow(stringResource(R.string.feed_website), page, R.drawable.ic_web, isOutside = true) { Folders.start(context, Intent(Intent.ACTION_VIEW, page.toUri())) } }
    }
  }
}

/** How often it's looked at, when it was and will be, and why that isn't more often. */
@Composable
private fun LooksGroup(app: AppModel, feed: Feed, isRefreshing: Boolean, mayRefresh: Boolean) {
  val context = LocalContext.current
  val store = app.swirl.feedRules
  val now = System.currentTimeMillis() / 1000.0
  val chosen = (feed.interval ?: USUAL_INTERVAL).coerceIn(300.0, 86_400.0)
  val notes = listOfNotNull(
    stringResource(R.string.feed_asked_interval, durationWords(feed.refreshInterval)).takeIf { feed.refreshInterval > chosen },
    feed.retryAfter?.takeIf { it > now }?.let { stringResource(R.string.feed_retry_after, DateFormat.getTimeFormat(context).format(Date((it * 1000).toLong()))) },
    stringResource(R.string.feed_backoff).takeIf { feed.failures > 0 },
    stringResource(R.string.feed_only_changes),
  )
  Group(Modifier.readable(), stringResource(R.string.feed_new_items), notes.joinToString("\n\n")) {
    row {
      ChoiceRow(stringResource(R.string.feed_how_often), listOf<Double?>(null) + withValue(intervalChoices, feed.interval), feed.interval, { intervalWords(it) }, icon = R.drawable.ic_schedule) {
        store.setInterval(feed.id, it)
      }
    }
    row { InfoRow(stringResource(R.string.feed_last_looked), feed.lastChecked?.let(Format::ago) ?: stringResource(R.string.feed_not_yet)) }
    val next = feed.nextRefresh
    if (next != null && feed.lastChecked != null) row {
      InfoRow(stringResource(R.string.feed_next_look), DateFormat.getTimeFormat(context).format(Date((next * 1000).toLong())))
    }
    feed.problem?.let { problem -> row { Note(problem, Modifier.padding(vertical = 12.dp), isProblem = true) } }
    row {
      Row(stringResource(R.string.feed_refresh_now), Modifier.clickable(!isRefreshing && mayRefresh, role = Role.Button) { app.swirl.feeds.refresh(feed.id) }, icon = R.drawable.ic_refresh, isEnabled = mayRefresh) {
        if (isRefreshing) LoadingIndicator()
      }
    }
  }
}

/**
 * A login for feeds that need one. What's typed goes to the engine, which keeps it encrypted and never sends it back, so the fields start
 * empty; an empty password or cookie keeps the one there is.
 */
@Composable
private fun LoginGroup(app: AppModel, feed: Feed) {
  val store = app.swirl.feedRules
  val haptics = LocalHaptics.current
  val scope = rememberCoroutineScope()
  var username by remember(feed.id) { mutableStateOf("") }
  // Not rememberTextFieldState, which would keep them in what Android writes down when it closes the app.
  val password = remember { TextFieldState() }
  val cookie = remember { TextFieldState() }
  var problem by remember { mutableStateOf<String?>(null) }
  var isSaving by remember { mutableStateOf(false) }
  val unchanged = stringResource(R.string.feed_unchanged)
  val mayChange = LocalMayChange.current
  val isEmpty = username.isEmpty() && password.text.isEmpty() && cookie.text.isEmpty()
  fun save() {
    if (isSaving || isEmpty || !mayChange) return
    isSaving = true
    problem = null
    val typed = Triple(username, password.text.toString(), cookie.text.toString())
    scope.launch {
      try {
        store.setLogin(feed.id, typed.first, typed.second, typed.third)
        password.clearText()
        cookie.clearText()
        haptics.success()
      } catch (e: CancellationException) {
        throw e
      } catch (e: Exception) {
        haptics.failure()
        problem = e.localizedMessage ?: e.toString()
      } finally {
        isSaving = false
      }
    }
  }
  Group(Modifier.readable(), stringResource(R.string.feed_login), stringResource(R.string.feed_login_note)) {
    row {
      InfoRow(
        stringResource(R.string.feed_login), stringResource(if (feed.hasLogin) R.string.saved_secret else R.string.none),
        valueColor = if (feed.hasLogin) LocalStatusColors.current.upload else MaterialTheme.colorScheme.onSurfaceVariant, icon = R.drawable.ic_key)
    }
    row {
      TextRow(stringResource(R.string.feed_user_name), username, { username = it.take(256) }, "", KeyboardOptions(autoCorrectEnabled = false, keyboardType = KeyboardType.Email, imeAction = ImeAction.Next))
    }
    row { SecretRow(stringResource(R.string.field_password), password, if (feed.hasLogin) unchanged else "", isPassword = true) }
    row { SecretRow(stringResource(R.string.feed_cookie), cookie, if (feed.hasLogin) unchanged else "uid=…; pass=…", isPassword = false, done = ::save) }
    problem?.let { text -> row { Note(text, Modifier.padding(vertical = 12.dp), isProblem = true) } }
    row {
      Row(Modifier.fillMaxWidth().heightIn(min = 60.dp).padding(horizontal = 16.dp, vertical = 8.dp), Arrangement.spacedBy(8.dp, Alignment.End), Alignment.CenterVertically) {
        if (isSaving) LoadingIndicator()
        if (feed.hasLogin) OutlinedButton({
          problem = null
          username = ""
          password.clearText()
          cookie.clearText()
          store.removeLogin(feed.id)
        }, enabled = !isSaving && mayChange) { Text(stringResource(R.string.feed_remove_login), color = MaterialTheme.colorScheme.error) }
        Button(::save, enabled = !isSaving && !isEmpty && mayChange) { Text(stringResource(R.string.feed_save_login)) }
      }
    }
  }
}

/** Typed without being seen, and not kept when Android closes the app, which would write it down. */
@Composable
private fun SecretRow(title: String, state: TextFieldState, hint: String, isPassword: Boolean, done: (() -> Unit)? = null) {
  val keyboard = KeyboardOptions(autoCorrectEnabled = false, keyboardType = KeyboardType.Password, imeAction = if (done != null) ImeAction.Done else ImeAction.Next)
  val mayChange = LocalMayChange.current
  val kind = Modifier.semantics { if (isPassword) contentType = ContentType.Password }
  if (isMaterial) {
    var isShown by remember { mutableStateOf(false) }
    return OutlinedSecureTextField(
      state, kind.fillMaxWidth().padding(horizontal = 16.dp, vertical = 8.dp), enabled = mayChange, label = { Text(title) }, placeholder = if (hint.isEmpty()) null else { { Text(hint) } },
      trailingIcon = if (state.text.isEmpty()) null else {
        {
          ActionIcon(if (isShown) R.drawable.ic_visibility_off else R.drawable.ic_visibility, stringResource(if (isShown) R.string.hide_password else R.string.show_password)) {
            isShown = !isShown
          }
        }
      },
      textObfuscationMode = if (isShown) TextObfuscationMode.Visible else TextObfuscationMode.RevealLastTyped, keyboardOptions = keyboard,
      onKeyboardAction = { perform -> if (done != null) done() else perform() }, shape = MaterialTheme.shapes.large)
  }
  val style = MaterialTheme.typography.bodyLarge
  val isAtEnd = !hasLargeText
  Row(Modifier.fillMaxWidth().alpha(if (mayChange) 1f else 0.45f).heightIn(min = 54.dp).padding(horizontal = 20.dp, vertical = 8.dp), Arrangement.spacedBy(12.dp), Alignment.CenterVertically) {
    Text(title, style = style)
    BasicSecureTextField(
      state, kind.weight(1f), enabled = mayChange, textStyle = style.copy(color = MaterialTheme.colorScheme.onSurface, textAlign = if (isAtEnd) TextAlign.End else TextAlign.Start), keyboardOptions = keyboard,
      onKeyboardAction = { perform -> if (done != null) done() else perform() }, cursorBrush = SolidColor(MaterialTheme.colorScheme.primary),
      decorator = { content -> HintBox(state.text.isEmpty(), title, hint, MaterialTheme.colorScheme.outline, style, isAtEnd, content = content) })
  }
}
