package app.bitrig.swirl.ui.settings

import androidx.compose.foundation.lazy.LazyListScope
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.getValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import app.bitrig.swirl.R
import app.bitrig.swirl.engine.remote.RemoteRight
import app.bitrig.swirl.ui.AppModel
import app.bitrig.swirl.ui.add.Note
import app.bitrig.swirl.ui.parts.LocalMayChange
import app.bitrig.swirl.ui.parts.readable
import app.bitrig.swirl.ui.remote.shownRight

/**
 * Settings that are the server's while one is shown (EngineSwitch.kt), which it only takes from a device that manages it there. The
 * switches, choices and steps inside show its values, and only take a touch where they can be changed. This phone's own settings stay as
 * they are, so a page wraps only what's the server's.
 */
@Composable
fun ServerSettings(app: AppModel, content: @Composable () -> Unit) = CompositionLocalProvider(LocalMayChange provides mayChangeSettings(app), content = content)

/** Whether the server's settings may be changed from here: always while this phone is shown, and on a server with the right to manage it. */
@Composable
fun mayChangeSettings(app: AppModel) = shownRight(app) >= RemoteRight.manage

/** Whose settings a page shows and why they can't be changed, while this device may only look at a server's. Null where they can. */
@Composable
fun lookOnlySettingsWords(app: AppModel, mayChange: Boolean): String? =
  if (mayChange) null else stringResource(R.string.remote_settings_look_only, app.swirl.remote.chosenServer?.name.orEmpty())

/**
 * Whose settings a page shows: nothing while this phone is shown, the server's name while one is, and why they can't be changed while this
 * device may only look at them.
 */
@Composable
fun whoseSettingsWords(app: AppModel, mayChange: Boolean): String? {
  val chosen by app.swirl.remote.chosen.collectAsStateWithLifecycle()
  if (chosen == null) return null
  return lookOnlySettingsWords(app, mayChange) ?: stringResource(R.string.remote_settings_of, app.swirl.remote.chosenServer?.name.orEmpty())
}

/** For the parts of a page that stay this phone's while a server is shown, such as its conditions: says so then, and nothing otherwise. */
@Composable
fun phoneOwnWords(app: AppModel): String? {
  val chosen by app.swirl.remote.chosen.collectAsStateWithLifecycle()
  if (chosen == null) return null
  return stringResource(R.string.remote_phone_own, app.swirl.remote.chosenServer?.name.orEmpty())
}

/** Whether a server is shown, whose pages the settings then are. */
@Composable
fun isServerShown(app: AppModel): Boolean = app.swirl.remote.chosen.collectAsStateWithLifecycle().value != null

/** The same words above a page of the server's settings. */
fun LazyListScope.serverSettingsNote(words: String?) {
  if (words != null) item("server settings") { Note(words, Modifier.readable()) }
}
