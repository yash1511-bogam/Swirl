package app.bitrig.swirl.ui.settings

import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.selected
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import app.bitrig.swirl.BuildConfig
import app.bitrig.swirl.R
import app.bitrig.swirl.feel.LocalHaptics
import app.bitrig.swirl.system.Format
import app.bitrig.swirl.system.Updates
import app.bitrig.swirl.ui.AppModel
import app.bitrig.swirl.ui.backup.BackupPage
import app.bitrig.swirl.ui.categories.CategoriesPage
import app.bitrig.swirl.ui.categories.CategoryEditor
import app.bitrig.swirl.ui.categories.RuleEditor
import app.bitrig.swirl.ui.parts.Button
import app.bitrig.swirl.ui.parts.Card
import app.bitrig.swirl.ui.parts.Group
import app.bitrig.swirl.ui.parts.ListPage
import app.bitrig.swirl.ui.parts.Row
import app.bitrig.swirl.ui.parts.Sign
import app.bitrig.swirl.ui.parts.readable
import app.bitrig.swirl.ui.remote.RemotePage
import app.bitrig.swirl.ui.shell.StorageRow
import app.bitrig.swirl.ui.theme.Hue
import app.bitrig.swirl.ui.theme.LocalStatusColors
import app.bitrig.swirl.ui.theme.isMaterial
import app.bitrig.swirl.ui.welcome.Logo

/** The panes of the Mac app's settings, and two that only a phone needs. */
enum class Pane(val title: Int, val icon: Int, val hue: Hue) {
  general(R.string.general, R.drawable.ic_sign_general, Hue.Graphite),
  appearance(R.string.appearance, R.drawable.ic_sign_appearance, Hue.Amber),
  touch(R.string.touch_feel, R.drawable.ic_sign_touch, Hue.Rose),
  haptics(R.string.haptics, R.drawable.ic_sign_haptics, Hue.Orange),
  notifications(R.string.notifications, R.drawable.ic_sign_notifications, Hue.Coral),
  widgets(R.string.widgets, R.drawable.ic_sign_widgets, Hue.Teal),
  downloads(R.string.downloads, R.drawable.ic_sign_downloads, Hue.Blue),
  categories(R.string.categories, R.drawable.ic_sign_folder, Hue.Orange),
  queue(R.string.queue, R.drawable.ic_sign_queue, Hue.Teal),
  bandwidth(R.string.bandwidth, R.drawable.ic_sign_bandwidth, Hue.Sky),
  backup(R.string.backup_moving, R.drawable.ic_sign_drive, Hue.Green),
  battery(R.string.network_battery, R.drawable.ic_sign_battery, Hue.Green),
  connection(R.string.connection, R.drawable.ic_sign_connection, Hue.Sky),
  privacy(R.string.privacy, R.drawable.ic_sign_privacy, Hue.Blue),
  advanced(R.string.advanced, R.drawable.ic_sign_advanced, Hue.Graphite),
  remote(R.string.remote_control, R.drawable.ic_sign_network, Hue.Sky),
  help(R.string.swirl_help, R.drawable.ic_sign_help, Hue.Amber),
  openSource(R.string.open_source, R.drawable.ic_sign_source, Hue.Rose),
  terms(R.string.terms, R.drawable.ic_sign_terms, Hue.Graphite),
  policy(R.string.privacy_policy, R.drawable.ic_sign_policy, Hue.Green),
}

/** @param beside The page that's open beside this one, where there's room for it. */
@Composable
fun SettingsPage(app: AppModel, beside: String?) {
  val update by Updates.available.collectAsStateWithLifecycle()
  val hasMotor = LocalHaptics.current.isAvailable
  val isMaterial = isMaterial
  val list = rememberLazyListState()
  // A list keeps its place when something is added on top, so a notice that comes while this is open would be out of sight.
  LaunchedEffect(update != null) { if (update != null && list.firstVisibleItemIndex <= 1 && list.firstVisibleItemScrollOffset == 0) list.requestScrollToItem(0) }
  ListPage(stringResource(R.string.settings), null, state = list) {
    update?.let { item("update") { Group(modifier = Modifier.readable()) { 
      row { UpdateRow(app, it) }
      if (it.newer.any { release -> release.changes.isNotEmpty() }) row { WhatsNewRow(it) }
    } } }
    if (!isMaterial) item("swirl") { About(app) }
    item("app") { Panes(app, beside, R.string.app_section, listOfNotNull(Pane.general, Pane.appearance, Pane.touch, Pane.haptics.takeIf { hasMotor }, Pane.notifications, Pane.widgets)) }
    item("transfers") { Panes(app, beside, R.string.transfers, listOf(Pane.downloads, Pane.categories, Pane.queue, Pane.bandwidth, Pane.backup)) }
    item("network") { Panes(app, beside, R.string.network_section, listOf(Pane.battery, Pane.connection, Pane.privacy, Pane.remote, Pane.advanced)) }
    item("about") { Panes(app, beside, R.string.about_section, listOf(Pane.help, Pane.openSource)) }
    item("legal") { Panes(app, beside, R.string.legal_section, listOf(Pane.terms, Pane.policy)) }
    item("storage") { StorageRow(app, if (isMaterial) Modifier.readable().padding(horizontal = 16.dp, vertical = 8.dp) else Modifier.readable()) }
  }
}

@Composable
private fun Panes(app: AppModel, beside: String?, title: Int, panes: List<Pane>) {
  val (hasNotifications) = rememberNotificationsAllowed()
  Group(Modifier.readable(), stringResource(title)) {
    panes.forEach { pane ->
      row {
        val colors = MaterialTheme.colorScheme
        val page = "settings/${pane.name}"
        val isOpen = page == beside
        Row(
          stringResource(pane.title),
          Modifier.background(if (isOpen) colors.secondaryContainer else Color.Transparent).clickable(role = Role.Button) { if (beside == null) app.open(page) else app.openBeside(page, canClose = false) }
            .semantics { if (beside != null) selected = isOpen }.heightIn(min = 62.dp),
          start = { Sign(pane.icon, pane.hue) },
        ) {
          // So that it's found by who said no at first.
          if (pane == Pane.notifications && !hasNotifications) Text(stringResource(R.string.off), color = colors.onSurfaceVariant, style = MaterialTheme.typography.bodyLarge)
          Icon(painterResource(R.drawable.ic_chevron_right), null, Modifier.size(22.dp), colors.outline)
        }
      }
    }
  }
}

/** The app itself, with everything it has ever transferred. */
@Composable
private fun About(app: AppModel) {
  val state by app.transfers.state.collectAsStateWithLifecycle()
  val style = MaterialTheme.typography.bodySmall.copy(color = MaterialTheme.colorScheme.onSurfaceVariant, fontFeatureSettings = "tnum")
  Card(Modifier.readable()) {
    Row(Modifier.padding(20.dp).semantics(mergeDescendants = true) {}, Arrangement.spacedBy(16.dp), Alignment.CenterVertically) {
      Logo(app.logoFilm, 54.dp)
      Column(verticalArrangement = Arrangement.spacedBy(2.dp)) {
        Text(stringResource(R.string.app_name), style = MaterialTheme.typography.titleLarge.copy(fontWeight = FontWeight.Bold))
        Text(stringResource(R.string.version_name, BuildConfig.VERSION_NAME), color = MaterialTheme.colorScheme.onSurfaceVariant, style = MaterialTheme.typography.bodyMedium)
        Text("↓ ${Format.bytes(state.statistics.allTimeDownloaded)}  ↑ ${Format.bytes(state.statistics.allTimeUploaded)}", style = style)
      }
    }
  }
}

@Composable
fun SettingsSection(app: AppModel, name: String, back: (() -> Unit)?) {
  // Pages that open from a pane always have a way back, also beside the list.
  if (name.startsWith("category/")) return CategoryEditor(app, name.substringAfter('/'), back ?: app::back)
  if (name.startsWith("rule/")) return RuleEditor(app, name.substringAfter('/'), back ?: app::back)
  when (Pane.entries.firstOrNull { it.name == name }) {
    Pane.general -> GeneralSettings(app, back)
    Pane.appearance -> AppearanceSettings(app, back)
    Pane.touch -> TouchSettings(app, back)
    Pane.haptics -> HapticsPage(app, back)
    Pane.notifications -> NotificationSettings(app, back)
    Pane.widgets -> WidgetSettings(app, back)
    Pane.downloads -> DownloadSettings(app, back)
    Pane.categories -> CategoriesPage(app, back)
    Pane.backup -> BackupPage(app, back)
    Pane.queue -> QueueSettings(app, back)
    Pane.bandwidth -> BandwidthSettings(app, back)
    Pane.battery -> BatterySettings(app, back)
    Pane.connection -> ConnectionSettings(app, back)
    Pane.privacy -> PrivacySettings(app, back)
    Pane.advanced -> AdvancedSettings(app, back)
    Pane.remote -> RemotePage(app, "", back ?: app::back)
    Pane.help -> HelpPage(back, app)
    Pane.openSource -> OpenSourcePage(back)
    Pane.terms -> TermsPage(back)
    Pane.policy -> PolicyPage(back)
    null -> Unit
  }
}
