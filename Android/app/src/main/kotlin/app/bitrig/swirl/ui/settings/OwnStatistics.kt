package app.bitrig.swirl.ui.settings

import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import app.bitrig.swirl.engine.Statistics
import app.bitrig.swirl.store.EngineSettings
import app.bitrig.swirl.ui.AppModel

/**
 * The statistics of this phone's own engine, also while a server is shown: for the parts of a page that stay about this phone, such as
 * its conditions and mobile data, so that what they show is what their buttons change. The shown server's are in `transfers.state` instead.
 */
@Composable
fun ownStatistics(app: AppModel): Statistics {
  val chosen by app.swirl.remote.chosen.collectAsStateWithLifecycle()
  val shown by app.transfers.state.collectAsStateWithLifecycle()
  val own by app.swirl.remote.ownStatistics.collectAsStateWithLifecycle(null)
  // Until this phone's engine has said, nothing of the server's stands in for it.
  return if (chosen == null) shown.statistics else own ?: Statistics()
}

/**
 * This phone's own settings, also while a server is shown, for the page of its network and battery, whose conditions stay this phone's.
 * Null while a server is shown and this phone's engine hasn't said yet: nothing of the server's stands in for them.
 */
@Composable
fun ownSettings(app: AppModel): EngineSettings? {
  val chosen by app.swirl.remote.chosen.collectAsStateWithLifecycle()
  val shown by app.settings.state.collectAsStateWithLifecycle()
  val own by app.swirl.remote.ownSettings.collectAsStateWithLifecycle(null)
  return if (chosen == null) shown else own?.let(::EngineSettings)
}
