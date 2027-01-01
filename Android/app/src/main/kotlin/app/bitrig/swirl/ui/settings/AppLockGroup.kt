package app.bitrig.swirl.ui.settings

import android.app.Activity
import android.content.Context
import android.content.ContextWrapper
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import app.bitrig.swirl.R
import app.bitrig.swirl.store.EngineSettings
import app.bitrig.swirl.system.AppLock
import app.bitrig.swirl.ui.AppModel
import app.bitrig.swirl.ui.parts.Button
import app.bitrig.swirl.ui.parts.Group
import app.bitrig.swirl.ui.parts.SwitchRow
import app.bitrig.swirl.ui.parts.readable

/** The lock on the Privacy page. Turning it on asks first, so that it's known to open before it's needed. */
@Composable
fun AppLockGroup(app: AppModel) {
  val settings by app.settings.state.collectAsStateWithLifecycle()
  val context = LocalContext.current
  var problem by remember { mutableStateOf<String?>(null) }
  val needsCode = stringResource(R.string.app_lock_needs_code)
  val footer = listOfNotNull(problem, stringResource(R.string.app_lock_note), stringResource(R.string.app_lock_covers)).joinToString("\n\n")
  Group(Modifier.readable(), stringResource(R.string.app_lock), footer) {
    row {
      SwitchRow(stringResource(R.string.lock_swirl), settings.locksApp, icon = R.drawable.ic_lock) { isOn ->
        val activity = context.activity
        if (!isOn) {
          problem = null
          app.settings.set(EngineSettings::locksApp, false)
        } else if (activity == null || !AppLock.canAsk(context)) {
          problem = needsCode
        } else {
          AppLock.turnOn(activity) { isYes ->
            if (isYes) {
              problem = null
              app.settings.set(EngineSettings::locksApp, true)
            }
          }
        }
      }
    }
  }
}

/** What shows instead of the app's screens while it's locked. It takes every touch, so nothing behind it can be used. */
@Composable
fun LockCover(unlock: () -> Unit) {
  Surface(Modifier.fillMaxSize(), color = MaterialTheme.colorScheme.background) {
    Column(Modifier.fillMaxSize().padding(32.dp), Arrangement.spacedBy(20.dp, Alignment.CenterVertically), Alignment.CenterHorizontally) {
      Icon(painterResource(R.drawable.ic_lock), null, Modifier.size(48.dp), MaterialTheme.colorScheme.onSurfaceVariant)
      Text(stringResource(R.string.swirl_is_locked), Modifier.semantics { heading() }, style = MaterialTheme.typography.headlineSmall, textAlign = TextAlign.Center)
      Button(unlock) { Text(stringResource(R.string.unlock)) }
    }
  }
}

private val Context.activity: Activity? get() = generateSequence(this) { (it as? ContextWrapper)?.baseContext }.filterIsInstance<Activity>().firstOrNull()
