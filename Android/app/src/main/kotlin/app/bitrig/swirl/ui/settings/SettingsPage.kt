package app.bitrig.swirl.ui.settings

import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.material3.Button
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import app.bitrig.swirl.R
import app.bitrig.swirl.feel.LocalHaptics
import app.bitrig.swirl.system.Release
import app.bitrig.swirl.system.Updates
import app.bitrig.swirl.ui.AppModel
import app.bitrig.swirl.ui.parts.Badge
import app.bitrig.swirl.ui.parts.Group
import app.bitrig.swirl.ui.parts.ListPage
import app.bitrig.swirl.ui.parts.Row
import app.bitrig.swirl.ui.parts.readable
import app.bitrig.swirl.ui.shell.StorageRow
import app.bitrig.swirl.ui.theme.LocalStatusColors

/** The panes of the Mac app's settings, and two that only a phone needs. */
enum class Pane(val title: Int, val icon: Int, val tone: Int) {
  general(R.string.general, R.drawable.ic_settings, 0),
  appearance(R.string.appearance, R.drawable.ic_contrast, 1),
  touch(R.string.touch_feel, R.drawable.ic_touch, 2),
  haptics(R.string.haptics, R.drawable.ic_vibration, 1),
  notifications(R.string.notifications, R.drawable.ic_notifications, 1),
  widgets(R.string.widgets, R.drawable.ic_widgets, 0),
  downloads(R.string.downloads, R.drawable.ic_download, 0),
  queue(R.string.queue, R.drawable.ic_queue, 1),
  bandwidth(R.string.bandwidth, R.drawable.ic_speed, 2),
  battery(R.string.network_battery, R.drawable.ic_battery, 2),
  connection(R.string.connection, R.drawable.ic_connection, 0),
  privacy(R.string.privacy, R.drawable.ic_privacy, 1),
  advanced(R.string.advanced, R.drawable.ic_tune, 2),
  help(R.string.swirl_help, R.drawable.ic_help, 0),
  openSource(R.string.open_source, R.drawable.ic_favorite, 1),
}

@Composable
fun SettingsPage(app: AppModel) {
  val update by Updates.available.collectAsStateWithLifecycle()
  val hasMotor = LocalHaptics.current.isAvailable
  ListPage(stringResource(R.string.settings), null) {
    update?.let { item("update") { UpdateNotice(it) } }
    item("app") { Panes(app, R.string.app_section, listOfNotNull(Pane.general, Pane.appearance, Pane.touch, Pane.haptics.takeIf { hasMotor }, Pane.notifications, Pane.widgets)) }
    item("transfers") { Panes(app, R.string.transfers, listOf(Pane.downloads, Pane.queue, Pane.bandwidth)) }
    item("network") { Panes(app, R.string.network_section, listOf(Pane.battery, Pane.connection, Pane.privacy, Pane.advanced)) }
    item("about") { Panes(app, R.string.about_section, listOf(Pane.help, Pane.openSource)) }
    item("storage") { StorageRow(app, Modifier.readable().padding(horizontal = 16.dp, vertical = 8.dp)) }
  }
}

@Composable
private fun Panes(app: AppModel, title: Int, panes: List<Pane>) {
  Group(Modifier.readable(), stringResource(title)) {
    panes.forEach { pane ->
      row {
        val colors = MaterialTheme.colorScheme
        Row(
          stringResource(pane.title),
          Modifier.clickable(role = Role.Button) { app.open("settings/${pane.name}") },
          start = { PaneBadge(pane) },
        ) { Icon(painterResource(R.drawable.ic_chevron_right), null, Modifier.size(22.dp), colors.outline) }
      }
    }
  }
}

/** Shows up when there's a newer version on GitHub. */
@Composable
private fun UpdateNotice(shown: Release) {
  val context = LocalContext.current
  Group(modifier = Modifier.readable()) {
    row {
      Row(stringResource(R.string.update_available), detail = stringResource(R.string.version_name, shown.version), icon = R.drawable.ic_update, iconColor = LocalStatusColors.current.upload) {
        Button({ Updates.open(context, shown) }) { Text(stringResource(R.string.update_dots)) }
      }
    }
  }
}

@Composable
fun SettingsSection(app: AppModel, name: String, back: () -> Unit) {
  when (Pane.entries.firstOrNull { it.name == name }) {
    Pane.general -> GeneralSettings(app, back)
    Pane.appearance -> AppearanceSettings(app, back)
    Pane.touch -> TouchSettings(app, back)
    Pane.haptics -> HapticsPage(app, back)
    Pane.notifications -> NotificationSettings(app, back)
    Pane.widgets -> WidgetSettings(app, back)
    Pane.downloads -> DownloadSettings(app, back)
    Pane.queue -> QueueSettings(app, back)
    Pane.bandwidth -> BandwidthSettings(app, back)
    Pane.battery -> BatterySettings(app, back)
    Pane.connection -> ConnectionSettings(app, back)
    Pane.privacy -> PrivacySettings(app, back)
    Pane.advanced -> AdvancedSettings(app, back)
    Pane.help -> HelpPage(back)
    Pane.openSource -> OpenSourcePage(back)
    null -> Unit
  }
}

/** The pane's icon in one of the theme's container colours. */
@Composable
internal fun PaneBadge(pane: Pane) {
  val colors = MaterialTheme.colorScheme
  val (back: Color, front: Color) = when (pane.tone) {
    0 -> colors.primaryContainer to colors.onPrimaryContainer
    1 -> colors.secondaryContainer to colors.onSecondaryContainer
    else -> colors.tertiaryContainer to colors.onTertiaryContainer
  }
  Badge(pane.icon, back, front)
}
