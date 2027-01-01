package app.bitrig.swirl

import android.content.Context
import android.content.Intent
import android.os.Build
import android.os.Bundle
import androidx.activity.ComponentActivity
import androidx.activity.SystemBarStyle
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.activity.viewModels
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.remember
import androidx.compose.ui.Modifier
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.core.splashscreen.SplashScreen.Companion.installSplashScreen
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.lifecycle.lifecycleScope
import app.bitrig.swirl.feel.LocalOrigins
import app.bitrig.swirl.feel.Origins
import app.bitrig.swirl.store.Swirl
import app.bitrig.swirl.system.AppLock
import app.bitrig.swirl.system.DeviceKeys
import app.bitrig.swirl.system.Format
import app.bitrig.swirl.system.Languages
import app.bitrig.swirl.ui.Actions
import app.bitrig.swirl.ui.AppModel
import app.bitrig.swirl.ui.cloud.ShellQuestionDialog
import app.bitrig.swirl.ui.settings.LockCover
import app.bitrig.swirl.ui.shell.Shell
import app.bitrig.swirl.ui.theme.LocalIsDark
import app.bitrig.swirl.ui.theme.SwirlTheme
import app.bitrig.swirl.ui.welcome.LogoFilmPage
import app.bitrig.swirl.ui.welcome.Welcome
import app.bitrig.swirl.widget.Widgets
import kotlinx.coroutines.launch

class MainActivity : ComponentActivity() {
  private val app: AppModel by viewModels()
  /** An intent that has to wait until the window may read the clipboard. */
  private var waiting: Intent? = null

  override fun attachBaseContext(base: Context) = super.attachBaseContext(Languages.wrap(base))

  override fun onCreate(savedInstanceState: Bundle?) {
    installSplashScreen()
    super.onCreate(savedInstanceState)
    enableEdgeToEdge()
    if (BuildConfig.DEBUG) Demo.prepare(intent)
    Format.use(this)
    if (savedInstanceState == null) receive(intent)
    if (BuildConfig.DEBUG) Demo.listen(this, app)
    val swirl = Swirl.get(this)

    setContent {
      val prefs by swirl.prefs.state.collectAsStateWithLifecycle()
      val settings by swirl.settings.state.collectAsStateWithLifecycle()
      SwirlTheme(prefs, settings.appearance, { swirl.prefs.values.haptics }) {
        val isDark = LocalIsDark.current
        LaunchedEffect(isDark) {
          val style = if (isDark) SystemBarStyle.dark(0) else SystemBarStyle.light(0, 0)
          enableEdgeToEdge(style, style)
        }
        CompositionLocalProvider(LocalOrigins provides remember { Origins() }) {
          val isLocked by AppLock.isLocked.collectAsStateWithLifecycle()
          val isCovered = settings.locksApp && isLocked
          // The phone's list of recent apps shows nothing of Swirl while its lock is on.
          LaunchedEffect(settings.locksApp) { if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) setRecentsScreenshotEnabled(!settings.locksApp) }
          Box(Modifier.fillMaxSize()) {
            // While it's covered, TalkBack can't read what's behind the cover either.
            Box(Modifier.fillMaxSize().then(if (isCovered) Modifier.clearAndSetSemantics {} else Modifier)) {
              if (prefs.hasFinishedSetup) Box(Modifier.fillMaxSize().then(app.logoFilm.behind)) { Shell(app) }
              Welcome(app)
              LogoFilmPage(app.logoFilm)
              // What an SSH server asks while signing in, over whatever is shown.
              ShellQuestionDialog(swirl)
            }
            if (isCovered) LockCover { AppLock.unlock(this@MainActivity) }
          }
        }
      }
    }
    lifecycleScope.launch { Widgets.offerPreviews(applicationContext) }
  }

  override fun onNewIntent(intent: Intent) {
    super.onNewIntent(intent)
    setIntent(intent)
    receive(intent)
  }

  override fun onStart() {
    super.onStart()
    AppLock.cameBack(this, Swirl.get(this).settings.values.locksApp)
    // Keys in the Keystore that want the person ask over this screen.
    DeviceKeys.front = java.lang.ref.WeakReference(this)
  }

  override fun onStop() {
    super.onStop()
    AppLock.wentAway(Swirl.get(this).settings.values.locksApp)
    if (DeviceKeys.front?.get() === this) DeviceKeys.front = null
  }

  private fun receive(intent: Intent) {
    if (BuildConfig.DEBUG) Demo.show(app, intent)
    if (intent.action == Actions.PASTE && !hasWindowFocus()) waiting = intent else app.handle(intent)
  }

  override fun onWindowFocusChanged(hasFocus: Boolean) {
    super.onWindowFocusChanged(hasFocus)
    if (hasFocus) waiting?.let {
      waiting = null
      app.handle(it)
    }
  }
}
