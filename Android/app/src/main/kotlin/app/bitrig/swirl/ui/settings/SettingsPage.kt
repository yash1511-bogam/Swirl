package app.bitrig.swirl.ui.settings

import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import app.bitrig.swirl.BuildConfig
import app.bitrig.swirl.R
import app.bitrig.swirl.feel.LocalHaptics
import app.bitrig.swirl.system.Format
import app.bitrig.swirl.system.Release
import app.bitrig.swirl.system.Updates
import app.bitrig.swirl.ui.AppModel
import app.bitrig.swirl.ui.parts.Badge
import app.bitrig.swirl.ui.parts.Button
import app.bitrig.swirl.ui.parts.Card
import app.bitrig.swirl.ui.parts.Group
import app.bitrig.swirl.ui.parts.LayeredArrow
import app.bitrig.swirl.ui.parts.ListPage
import app.bitrig.swirl.ui.parts.Row
import app.bitrig.swirl.ui.parts.readable
import app.bitrig.swirl.ui.shell.StorageRow
import app.bitrig.swirl.ui.theme.LocalStatusColors
import app.bitrig.swirl.ui.theme.isMaterial

/** The panes of the Mac app's settings, and two that only a phone needs. */
/** @property tint The colour of its sign, the same as on the iPhone. */
enum class Pane(val title: Int, val icon: Int, val tone: Int, val tint: Color) {
  general(R.string.general, R.drawable.ic_settings, 0, Color(0xFF8E8E93)),
  appearance(R.string.appearance, R.drawable.ic_contrast, 1, Color(0xFF6155F5)),
  touch(R.string.touch_feel, R.drawable.ic_touch, 2, Color(0xFFFF2D55)),
  haptics(R.string.haptics, R.drawable.ic_vibration, 1, Color(0xFFFF8D28)),
  notifications(R.string.notifications, R.drawable.ic_notifications, 1, Color(0xFFFF383C)),
  widgets(R.string.widgets, R.drawable.ic_widgets, 0, Color(0xFFCB30E0)),
  downloads(R.string.downloads, R.drawable.ic_download, 0, Color(0xFF007AFF)),
  queue(R.string.queue, R.drawable.ic_queue, 1, Color(0xFF00B5C3)),
  bandwidth(R.string.bandwidth, R.drawable.ic_speed, 2, Color(0xFF6155F5)),
  battery(R.string.network_battery, R.drawable.ic_battery, 2, Color(0xFF34C759)),
  connection(R.string.connection, R.drawable.ic_connection, 0, Color(0xFF00B0D8)),
  privacy(R.string.privacy, R.drawable.ic_privacy, 1, Color(0xFF007AFF)),
  advanced(R.string.advanced, R.drawable.ic_tune, 2, Color(0xFF8E8E93)),
  help(R.string.swirl_help, R.drawable.ic_help, 0, Color(0xFF007AFF)),
  openSource(R.string.open_source, R.drawable.ic_favorite, 1, Color(0xFFFF2D55)),
}

@Composable
fun SettingsPage(app: AppModel) {
  val update by Updates.available.collectAsStateWithLifecycle()
  val hasMotor = LocalHaptics.current.isAvailable
  val isMaterial = isMaterial
  ListPage(stringResource(R.string.settings), null) {
    update?.let { item("update") { UpdateNotice(it) } }
    if (!isMaterial) item("swirl") { About(app) }
    item("app") { Panes(app, R.string.app_section, listOfNotNull(Pane.general, Pane.appearance, Pane.touch, Pane.haptics.takeIf { hasMotor }, Pane.notifications, Pane.widgets)) }
    item("transfers") { Panes(app, R.string.transfers, listOf(Pane.downloads, Pane.queue, Pane.bandwidth)) }
    item("network") { Panes(app, R.string.network_section, listOf(Pane.battery, Pane.connection, Pane.privacy, Pane.advanced)) }
    item("about") { Panes(app, R.string.about_section, listOf(Pane.help, Pane.openSource)) }
    item("storage") { StorageRow(app, if (isMaterial) Modifier.readable().padding(horizontal = 16.dp, vertical = 8.dp) else Modifier.readable()) }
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
          Modifier.clickable(role = Role.Button) { app.open("settings/${pane.name}") }.heightIn(min = 62.dp),
          start = { PaneBadge(pane) },
        ) { Icon(painterResource(R.drawable.ic_chevron_right), null, Modifier.size(22.dp), colors.outline) }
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
      LayeredArrow(54.dp)
      Column(verticalArrangement = Arrangement.spacedBy(2.dp)) {
        Text(stringResource(R.string.app_name), style = MaterialTheme.typography.titleLarge.copy(fontWeight = FontWeight.Bold))
        Text(stringResource(R.string.version_name, BuildConfig.VERSION_NAME), color = MaterialTheme.colorScheme.onSurfaceVariant, style = MaterialTheme.typography.bodyMedium)
        Text("↓ ${Format.bytes(state.statistics.allTimeDownloaded)}  ↑ ${Format.bytes(state.statistics.allTimeUploaded)}", style = style)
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

/** The pane's icon, in its own colour or in one of the theme's. */
@Composable
internal fun PaneBadge(pane: Pane) {
  if (!isMaterial) return Badge(pane.icon, pane.tint, Color.White)
  val colors = MaterialTheme.colorScheme
  val (back: Color, front: Color) = when (pane.tone) {
    0 -> colors.primaryContainer to colors.onPrimaryContainer
    1 -> colors.secondaryContainer to colors.onSecondaryContainer
    else -> colors.tertiaryContainer to colors.onTertiaryContainer
  }
  Badge(pane.icon, back, front)
}
