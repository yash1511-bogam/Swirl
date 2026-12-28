package app.bitrig.swirl.ui.settings

import android.content.Context
import android.content.Intent
import android.os.PowerManager
import android.provider.Settings
import android.text.format.DateFormat
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.material3.TimePicker
import androidx.compose.material3.TimePickerDialog
import androidx.compose.material3.TimePickerDialogDefaults
import androidx.compose.material3.TimePickerDisplayMode
import androidx.compose.material3.ToggleButton
import androidx.compose.material3.ToggleButtonDefaults
import androidx.compose.material3.rememberTimePickerState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.runtime.snapshotFlow
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalResources
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.res.pluralStringResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import androidx.core.net.toUri
import androidx.lifecycle.compose.LifecycleResumeEffect
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import app.bitrig.swirl.R
import app.bitrig.swirl.feel.LocalHaptics
import app.bitrig.swirl.store.EngineSettings
import app.bitrig.swirl.store.SaveLocation
import app.bitrig.swirl.system.Folders
import app.bitrig.swirl.system.Format
import app.bitrig.swirl.ui.AppModel
import app.bitrig.swirl.ui.add.Note
import app.bitrig.swirl.ui.add.PlaceRow
import app.bitrig.swirl.ui.detail.RatioRow
import app.bitrig.swirl.ui.detail.SpeedLimitLine
import app.bitrig.swirl.ui.parts.ActionIcon
import app.bitrig.swirl.ui.parts.Button
import app.bitrig.swirl.ui.parts.ChoiceRow
import app.bitrig.swirl.ui.parts.Group
import app.bitrig.swirl.ui.parts.InfoRow
import app.bitrig.swirl.ui.parts.LinkRow
import app.bitrig.swirl.ui.parts.ListPage
import app.bitrig.swirl.ui.parts.Row
import app.bitrig.swirl.ui.parts.StepperRow
import app.bitrig.swirl.ui.parts.SwitchRow
import app.bitrig.swirl.ui.parts.TextButton
import app.bitrig.swirl.ui.parts.canvas
import app.bitrig.swirl.ui.parts.readable
import app.bitrig.swirl.ui.theme.LocalStatusColors
import app.bitrig.swirl.ui.theme.isMaterial
import java.text.DateFormatSymbols
import java.util.Calendar
import kotlinx.coroutines.flow.drop

@Composable
fun DownloadSettings(app: AppModel, back: (() -> Unit)?) {
  val settings by app.settings.state.collectAsStateWithLifecycle()
  val haptics = LocalHaptics.current
  ListPage(stringResource(Pane.downloads.title), back) {
    item {
      Group(Modifier.readable(), stringResource(R.string.when_downloading), stringResource(if (settings.asksWhereToSave) R.string.asks_note else R.string.saves_note)) {
        listOf(false to R.string.save_to_folder, true to R.string.ask_where).forEach { (asks, title) ->
          row {
            Row(
              stringResource(title), Modifier.clickable(settings.downloadCloud == null, role = Role.RadioButton) {
                if (settings.asksWhereToSave != asks) haptics.select()
                app.settings.set(EngineSettings::asksWhereToSave, asks)
              }, isEnabled = settings.downloadCloud == null,
            ) { if (settings.asksWhereToSave == asks) Icon(painterResource(R.drawable.ic_check), stringResource(R.string.on), tint = MaterialTheme.colorScheme.primary) }
          }
        }
        row { PlaceRow(app, app.settings.downloadLocation, stringResource(R.string.downloads_folder)) { app.settings.setDownloadLocation(it) } }
      }
    }
    if (app.settings.downloadLocation is SaveLocation.Cloud) item { Note(stringResource(R.string.cloud_note), modifier = Modifier.readable()) }
    item { Group(modifier = Modifier.readable()) { row { SwitchRow(stringResource(R.string.start_automatically), settings.startAutomatically) { app.settings.set(EngineSettings::startAutomatically, it) } } } }
  }
}

@Composable
fun QueueSettings(app: AppModel, back: (() -> Unit)?) {
  val settings by app.settings.state.collectAsStateWithLifecycle()
  val store = app.settings
  ListPage(stringResource(Pane.queue.title), back) {
    item {
      Group(modifier = Modifier.readable(), footer = stringResource(R.string.queue_note)) {
        row { StepperRow(stringResource(R.string.active_downloads), settings.maxActiveDownloads, 1..50) { store.set(EngineSettings::maxActiveDownloads, it) } }
        row { StepperRow(stringResource(R.string.active_seeds), settings.maxActiveSeeds, 1..100) { store.set(EngineSettings::maxActiveSeeds, it) } }
        row { StepperRow(stringResource(R.string.active_transfers), settings.maxActiveTorrents, 1..150) { store.set(EngineSettings::maxActiveTorrents, it) } }
      }
    }
    item {
      Group(Modifier.readable(), stringResource(R.string.seeding_goals)) {
        row { SwitchRow(stringResource(R.string.stop_at_ratio), settings.ratioLimitEnabled) { store.set(EngineSettings::ratioLimitEnabled, it) } }
        if (settings.ratioLimitEnabled) row { RatioRow(settings.ratioLimit) { store.set(EngineSettings::ratioLimit, it) } }
        row { SwitchRow(stringResource(R.string.stop_after_time), settings.seedTimeLimitEnabled) { store.set(EngineSettings::seedTimeLimitEnabled, it) } }
        if (settings.seedTimeLimitEnabled) row {
          val hours = settings.seedTimeLimitMinutes / 60
          StepperRow(stringResource(R.string.seeding_time), hours, 1..720, detail = pluralStringResource(R.plurals.hours_count, hours, hours)) { store.set(EngineSettings::seedTimeLimitMinutes, it * 60) }
        }
      }
    }
  }
}

/** A speed limit: with buttons for more and less, or with the iPhone's slider. */
@Composable
private fun SpeedRow(title: String, value: Int, step: Int, change: (Int) -> Unit) =
  if (isMaterial) StepperRow(title, value, 1..1_000_000, step, stringResource(R.string.kbps_unit), change = change) else SpeedLimitLine(title, value, 20.dp, change)

@Composable
fun BandwidthSettings(app: AppModel, back: (() -> Unit)?) {
  val settings by app.settings.state.collectAsStateWithLifecycle()
  val store = app.settings
  ListPage(stringResource(Pane.bandwidth.title), back) {
    item {
      Group(Modifier.readable(), stringResource(R.string.global_limits)) {
        row { SwitchRow(stringResource(R.string.limit_download_speed), settings.downloadLimitEnabled) { store.set(EngineSettings::downloadLimitEnabled, it) } }
        if (settings.downloadLimitEnabled) row { SpeedRow(stringResource(R.string.download), settings.downloadLimit, 500) { store.set(EngineSettings::downloadLimit, it) } }
        row { SwitchRow(stringResource(R.string.limit_upload_speed), settings.uploadLimitEnabled) { store.set(EngineSettings::uploadLimitEnabled, it) } }
        if (settings.uploadLimitEnabled) row { SpeedRow(stringResource(R.string.upload), settings.uploadLimit, 100) { store.set(EngineSettings::uploadLimit, it) } }
      }
    }
    item {
      Group(Modifier.readable(), stringResource(R.string.alternative_limits), stringResource(if (settings.alternativeSpeedsFromSchedule) R.string.from_schedule else R.string.alternative_where)) {
        row {
          SwitchRow(
            stringResource(R.string.use_alternative), settings.alternativeSpeedsEnabled,
            icon = if (settings.alternativeSpeedsEnabled) R.drawable.ic_turtle_fill else R.drawable.ic_turtle) { store.set(EngineSettings::alternativeSpeedsEnabled, it) }
        }
        row { SpeedRow(stringResource(R.string.download), settings.alternativeDownloadLimit, 50) { store.set(EngineSettings::alternativeDownloadLimit, it) } }
        row { SpeedRow(stringResource(R.string.upload), settings.alternativeUploadLimit, 10) { store.set(EngineSettings::alternativeUploadLimit, it) } }
      }
    }
    item {
      Group(Modifier.readable(), stringResource(R.string.schedule)) {
        row { SwitchRow(stringResource(R.string.use_schedule), settings.scheduleEnabled) { store.set(EngineSettings::scheduleEnabled, it) } }
        if (settings.scheduleEnabled) {
          row { TimeRow(stringResource(R.string.from), settings.scheduleStart) { store.set(EngineSettings::scheduleStart, it) } }
          row { TimeRow(stringResource(R.string.to), settings.scheduleEnd) { store.set(EngineSettings::scheduleEnd, it) } }
          row { DaysRow(settings.scheduleDays) { store.set(EngineSettings::scheduleDays, it) } }
        }
      }
    }
  }
}

@Composable
private fun TimeRow(title: String, minutes: Int, change: (Int) -> Unit) {
  val context = LocalContext.current
  var isOpen by remember { mutableStateOf(false) }
  val shown = DateFormat.getTimeFormat(context).format(Calendar.getInstance().apply { set(Calendar.HOUR_OF_DAY, minutes / 60); set(Calendar.MINUTE, minutes % 60) }.time)
  Row(title, Modifier.clickable(role = Role.Button) { isOpen = true }) { Text(shown, color = MaterialTheme.colorScheme.primary, style = MaterialTheme.typography.titleMedium) }
  if (!isOpen) return
  val state = rememberTimePickerState(minutes / 60, minutes % 60)
  val haptics = LocalHaptics.current
  LaunchedEffect(state) { snapshotFlow { state.hour to state.minute }.drop(1).collect { haptics.step() } }
  TimePickerDialog(
    { isOpen = false },
    {
      TextButton({
        isOpen = false
        change(state.hour * 60 + state.minute)
      }) { Text(stringResource(R.string.ok)) }
    },
    { TimePickerDialogDefaults.Title(TimePickerDisplayMode.Picker) }, dismissButton = { TextButton({ isOpen = false }) { Text(stringResource(R.string.cancel)) } }) { TimePicker(state) }
}

@Composable
private fun DaysRow(days: Set<Int>, change: (Set<Int>) -> Unit) {
  val haptics = LocalHaptics.current
  val locale = LocalResources.current.configuration.locales[0]
  val names = remember(locale) { DateFormatSymbols.getInstance(locale) }
  val first = Calendar.getInstance(locale).firstDayOfWeek
  Row(stringResource(R.string.days), below = {
    Row(Modifier.fillMaxWidth().padding(top = 8.dp), Arrangement.spacedBy(4.dp)) {
      // In the order of the person's own week.
      (0..6).map { (first - 1 + it) % 7 + 1 }.forEach { day ->
        ToggleButton(
          day in days,
          {
            haptics.switched(it)
            change(if (it) days + day else days - day)
          },
          Modifier.weight(1f).semantics { contentDescription = names.weekdays[day] }, colors = ToggleButtonDefaults.colors(containerColor = canvas), contentPadding = PaddingValues(0.dp),
        ) { Text(names.shortWeekdays[day].take(2), maxLines = 1) }
      }
    }
  })
}

@Composable
fun BatterySettings(app: AppModel, back: (() -> Unit)?) {
  val prefs by app.swirl.prefs.state.collectAsStateWithLifecycle()
  val context = LocalContext.current
  var isFree by remember { mutableStateOf(isUnrestricted(context)) }
  LifecycleResumeEffect(Unit) {
    isFree = isUnrestricted(context)
    onPauseOrDispose {}
  }
  ListPage(stringResource(Pane.battery.title), back) {
    item {
      Group(modifier = Modifier.readable()) {
        row { SwitchRow(stringResource(R.string.only_wifi), prefs.onlyWifi, stringResource(R.string.only_wifi_detail), R.drawable.ic_sign_network) { app.swirl.prefs.update { copy(onlyWifi = it) } } }
        row { SwitchRow(stringResource(R.string.low_battery), prefs.pausesOnLowBattery, stringResource(R.string.low_battery_detail), R.drawable.ic_sign_battery) { app.swirl.prefs.update { copy(pausesOnLowBattery = it) } } }
        row { SwitchRow(stringResource(R.string.keep_screen_on), prefs.keepsScreenOnWhilePlaying, icon = R.drawable.ic_brightness) { app.swirl.prefs.update { copy(keepsScreenOnWhilePlaying = it) } } }
      }
    }
    item {
      Group(Modifier.readable(), stringResource(R.string.background)) {
        row {
          Row(stringResource(R.string.battery_unrestricted), detail = stringResource(R.string.battery_unrestricted_detail) + " " + stringResource(R.string.battery_how)) {
            if (isFree) Icon(painterResource(R.drawable.ic_check_circle), stringResource(R.string.allowed), tint = LocalStatusColors.current.upload)
            else Button({ askForBackground(context) }) { Text(stringResource(R.string.allow)) }
          }
        }
      }
    }
  }
}

fun isUnrestricted(context: Context) = context.getSystemService(PowerManager::class.java).isIgnoringBatteryOptimizations(context.packageName)

/** Opens Swirl's own page in Android's settings, where its battery use can be changed, or else the list of all apps. */
fun askForBackground(context: Context) {
  if (!Folders.start(context, Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, "package:${context.packageName}".toUri()))) {
    Folders.start(context, Intent(Settings.ACTION_IGNORE_BATTERY_OPTIMIZATION_SETTINGS))
  }
}

@Composable
fun ConnectionSettings(app: AppModel, back: (() -> Unit)?) {
  val settings by app.settings.state.collectAsStateWithLifecycle()
  val state by app.transfers.state.collectAsStateWithLifecycle()
  val store = app.settings
  val status = LocalStatusColors.current
  ListPage(stringResource(Pane.connection.title), back) {
    item {
      Group(Modifier.readable(), stringResource(R.string.listening_port)) {
        row { StepperRow(stringResource(R.string.port), settings.listenPort, 1024..65535, isGrouped = false) { store.set(EngineSettings::listenPort, it) } }
        row { Row(stringResource(R.string.random)) { ActionIcon(R.drawable.ic_random, stringResource(R.string.random)) { store.set(EngineSettings::listenPort, (49152..65000).random()) } } }
        row { SwitchRow(stringResource(R.string.random_at_launch), settings.randomizePort) { store.set(EngineSettings::randomizePort, it) } }
        row {
          val isListening = state.statistics.isListening
          Row(
            if (isListening) stringResource(R.string.listening_on, state.statistics.listenPort.toString()) else stringResource(R.string.not_listening),
            icon = if (isListening) R.drawable.ic_check_circle else R.drawable.ic_warning, iconColor = if (isListening) status.upload else status.warning)
        }
      }
    }
    item {
      Group(Modifier.readable(), stringResource(R.string.connections)) {
        row { StepperRow(stringResource(R.string.max_connections), settings.maxConnections, 20..2000, 20) { store.set(EngineSettings::maxConnections, it) } }
        row { StepperRow(stringResource(R.string.per_transfer), settings.maxConnectionsPerTorrent, 5..500, 5) { store.set(EngineSettings::maxConnectionsPerTorrent, it) } }
        row { StepperRow(stringResource(R.string.upload_slots), settings.uploadSlots, 1..50) { store.set(EngineSettings::uploadSlots, it) } }
      }
    }
    item {
      Group(modifier = Modifier.readable(), footer = stringResource(R.string.encryption_note)) {
        row { ChoiceRow(stringResource(R.string.encryption), listOf("prefer", "require", "disabled"), settings.encryption, { stringResource(encryptionName(it)) }, icon = R.drawable.ic_lock) { store.set(EngineSettings::encryption, it) } }
      }
    }
  }
}

private fun encryptionName(mode: String) = when (mode) {
  "require" -> R.string.encryption_require
  "disabled" -> R.string.encryption_off
  else -> R.string.encryption_prefer
}

@Composable
fun PrivacySettings(app: AppModel, back: (() -> Unit)?) {
  val settings by app.settings.state.collectAsStateWithLifecycle()
  val store = app.settings
  ListPage(stringResource(Pane.privacy.title), back) {
    item {
      Group(Modifier.readable(), stringResource(R.string.peer_discovery), stringResource(R.string.discovery_note)) {
        row { SwitchRow(stringResource(R.string.dht), settings.dhtEnabled) { store.set(EngineSettings::dhtEnabled, it) } }
        row { SwitchRow(stringResource(R.string.pex), settings.pexEnabled) { store.set(EngineSettings::pexEnabled, it) } }
        row { SwitchRow(stringResource(R.string.lpd), settings.lpdEnabled && settings.localNetworkRequested) { store.set("lpdEnabled" to it, "localNetworkRequested" to (it || settings.localNetworkRequested)) } }
      }
    }
    item {
      Group(modifier = Modifier.readable(), footer = stringResource(R.string.privacy_note)) {
        row { LinkRow(stringResource(R.string.peer_encryption), stringResource(encryptionName(settings.encryption)), R.drawable.ic_lock) { app.open("settings/connection") } }
      }
    }
  }
}

@Composable
fun AdvancedSettings(app: AppModel, back: (() -> Unit)?) {
  val settings by app.settings.state.collectAsStateWithLifecycle()
  val state by app.transfers.state.collectAsStateWithLifecycle()
  val stats = state.statistics
  ListPage(stringResource(Pane.advanced.title), back) {
    item { Group(modifier = Modifier.readable()) { row { SwitchRow(stringResource(R.string.announce_all), settings.announceToAllTiers) { app.settings.set(EngineSettings::announceToAllTiers, it) } } } }
    item {
      Group(Modifier.readable(), stringResource(R.string.statistics)) {
        row { InfoRow(stringResource(R.string.downloaded_all_time), Format.bytes(stats.allTimeDownloaded), icon = R.drawable.ic_arrow_circle_down) }
        row { InfoRow(stringResource(R.string.uploaded_all_time), Format.bytes(stats.allTimeUploaded), icon = R.drawable.ic_arrow_circle_up) }
        row { InfoRow(stringResource(R.string.dht_nodes), Format.number(stats.dhtNodes), icon = R.drawable.ic_sign_connection) }
        row { InfoRow(stringResource(R.string.connected_peers), Format.number(stats.connectedPeers), icon = R.drawable.ic_group) }
      }
    }
  }
}
