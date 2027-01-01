package app.bitrig.swirl.ui.settings

import android.content.Context
import android.content.Intent
import android.os.PowerManager
import android.provider.Settings
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Row
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.res.pluralStringResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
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
import app.bitrig.swirl.ui.parts.readable
import app.bitrig.swirl.ui.theme.LocalStatusColors
import app.bitrig.swirl.ui.theme.isMaterial
import app.bitrig.swirl.ui.transfers.WaitingNotice

@Composable
fun DownloadSettings(app: AppModel, back: (() -> Unit)?) {
  val settings by app.settings.state.collectAsStateWithLifecycle()
  val haptics = LocalHaptics.current
  val mayChange = mayChangeSettings(app)
  // Whose settings these are, said above them; worked out here, since the list's own builder isn't composable.
  val whose = whoseSettingsWords(app, mayChange)
  ListPage(stringResource(Pane.downloads.title), back) {
    serverSettingsNote(whose)
    item {
      ServerSettings(app) {
        Group(Modifier.readable(), stringResource(R.string.when_downloading), stringResource(if (settings.asksWhereToSave) R.string.asks_note else R.string.saves_note)) {
          listOf(false to R.string.save_to_folder, true to R.string.ask_where).forEach { (asks, title) ->
            row {
              val isEnabled = settings.downloadCloud == null && mayChange
              Row(
                stringResource(title), Modifier.clickable(isEnabled, role = Role.RadioButton) {
                  if (settings.asksWhereToSave != asks) haptics.select()
                  app.settings.set(EngineSettings::asksWhereToSave, asks)
                }, isEnabled = isEnabled,
              ) { if (settings.asksWhereToSave == asks) Icon(painterResource(R.drawable.ic_check), stringResource(R.string.on), tint = MaterialTheme.colorScheme.primary) }
            }
          }
          row { PlaceRow(app, app.settings.downloadLocation, stringResource(R.string.downloads_folder), server = true) { app.settings.setDownloadLocation(it) } }
        }
      }
    }
    if (app.settings.downloadLocation is SaveLocation.Cloud) item { Note(stringResource(R.string.cloud_note), modifier = Modifier.readable()) }
    item {
      ServerSettings(app) {
        Group(modifier = Modifier.readable()) { row { SwitchRow(stringResource(R.string.start_automatically), settings.startAutomatically) { app.settings.set(EngineSettings::startAutomatically, it) } } }
      }
    }
    diskSpaceItems(app)
    watchedFolderItems(app)
    cloudTransferItems(app)
    cloudSeedingItems(app)
  }
}

@Composable
fun QueueSettings(app: AppModel, back: (() -> Unit)?) {
  val settings by app.settings.state.collectAsStateWithLifecycle()
  val store = app.settings
  val mayChange = mayChangeSettings(app)
  // Whose settings these are, said above them; worked out here, since the list's own builder isn't composable.
  val whose = whoseSettingsWords(app, mayChange)
  val isServer = isServerShown(app)
  ListPage(stringResource(Pane.queue.title), back) {
    serverSettingsNote(whose)
    item {
      ServerSettings(app) {
        Group(modifier = Modifier.readable(), footer = stringResource(R.string.queue_note)) {
          row { StepperRow(stringResource(R.string.active_downloads), settings.maxActiveDownloads, 1..50) { store.set(EngineSettings::maxActiveDownloads, it) } }
          row { StepperRow(stringResource(R.string.active_seeds), settings.maxActiveSeeds, 1..100) { store.set(EngineSettings::maxActiveSeeds, it) } }
          row { StepperRow(stringResource(R.string.active_transfers), settings.maxActiveTorrents, 1..150) { store.set(EngineSettings::maxActiveTorrents, it) } }
        }
      }
    }
    queueRuleItems(app)
    // A server's conditions are on its Queue page, as on the Mac; this phone's own are on the page of its network and battery.
    if (isServer) serverConditionItems(app)
    item {
      ServerSettings(app) {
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
    item { ServerSettings(app) { SuperSeedingGroup(app) } }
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
  val mayChange = mayChangeSettings(app)
  // Whose settings these are, said above them; worked out here, since the list's own builder isn't composable.
  val whose = whoseSettingsWords(app, mayChange)
  ListPage(stringResource(Pane.bandwidth.title), back) {
    serverSettingsNote(whose)
    item {
      ServerSettings(app) {
        Group(Modifier.readable(), stringResource(R.string.global_limits)) {
          row { SwitchRow(stringResource(R.string.limit_download_speed), settings.downloadLimitEnabled) { store.set(EngineSettings::downloadLimitEnabled, it) } }
          if (settings.downloadLimitEnabled) row { SpeedRow(stringResource(R.string.download), settings.downloadLimit, 500) { store.set(EngineSettings::downloadLimit, it) } }
          row { SwitchRow(stringResource(R.string.limit_upload_speed), settings.uploadLimitEnabled) { store.set(EngineSettings::uploadLimitEnabled, it) } }
          if (settings.uploadLimitEnabled) row { SpeedRow(stringResource(R.string.upload), settings.uploadLimit, 100) { store.set(EngineSettings::uploadLimit, it) } }
        }
      }
    }
    item {
      ServerSettings(app) {
        Group(Modifier.readable(), stringResource(R.string.alternative_limits), stringResource(if (settings.alternativeSpeedsFromSchedule) R.string.plan_from_plan else R.string.alternative_where)) {
          row {
            SwitchRow(
              stringResource(R.string.use_alternative), settings.alternativeSpeedsEnabled,
              icon = if (settings.alternativeSpeedsEnabled) R.drawable.ic_turtle_fill else R.drawable.ic_turtle) { store.set(EngineSettings::alternativeSpeedsEnabled, it) }
          }
          row { SpeedRow(stringResource(R.string.download), settings.alternativeDownloadLimit, 50) { store.set(EngineSettings::alternativeDownloadLimit, it) } }
          row { SpeedRow(stringResource(R.string.upload), settings.alternativeUploadLimit, 10) { store.set(EngineSettings::alternativeUploadLimit, it) } }
        }
      }
    }
    item { ServerSettings(app) { TimePlansGroup(app) } }
    item { ServerSettings(app) { UploadSpeedGroup(app) } }
  }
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
  // What holds back this phone's transfers, whose conditions this page shows, also while a server is shown: "Continue" changes them.
  val own = ownStatistics(app)
  val phoneOwn = phoneOwnWords(app)
  ListPage(stringResource(Pane.battery.title), back) {
    // The page is about this phone's network and battery, whatever the screens show.
    if (phoneOwn != null) item("this phone") { Note(phoneOwn + " " + stringResource(R.string.remote_conditions_there), Modifier.readable()) }
    own.waiting?.let { reason -> item("waiting") { WaitingNotice(app, reason, Modifier.readable(), isHere = true) } }
    // The engine's conditions, the same as on the other devices.
    item { ConditionGroups(app) }
    item {
      Group(modifier = Modifier.readable()) {
        row { SwitchRow(stringResource(R.string.keep_screen_on), prefs.keepsScreenOnWhilePlaying, icon = R.drawable.ic_brightness) { app.swirl.prefs.update { copy(keepsScreenOnWhilePlaying = it) } } }
      }
    }
    item { AwakeSettings(app) }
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
  val store = app.settings
  val mayChange = mayChangeSettings(app)
  // Whose settings these are, said above them; worked out here, since the list's own builder isn't composable.
  val whose = whoseSettingsWords(app, mayChange)
  ListPage(stringResource(Pane.connection.title), back) {
    serverSettingsNote(whose)
    item {
      ServerSettings(app) {
        Group(Modifier.readable(), stringResource(R.string.listening_port)) {
          row { StepperRow(stringResource(R.string.port), settings.listenPort, 1024..65535, isGrouped = false) { store.set(EngineSettings::listenPort, it) } }
          row {
            Row(stringResource(R.string.random), isEnabled = mayChange) {
              ActionIcon(R.drawable.ic_random, stringResource(R.string.random), isEnabled = mayChange) { store.set(EngineSettings::listenPort, (49152..65000).random()) }
            }
          }
          row { SwitchRow(stringResource(R.string.random_at_launch), settings.randomizePort) { store.set(EngineSettings::randomizePort, it) } }
        }
      }
    }
    item { ReachabilityGroup(app) }
    item { ServerSettings(app) { PortMappingGroup(app) } }
    item {
      ServerSettings(app) {
        Group(Modifier.readable(), stringResource(R.string.connections)) {
          row { StepperRow(stringResource(R.string.max_connections), settings.maxConnections, 20..2000, 20) { store.set(EngineSettings::maxConnections, it) } }
          row { StepperRow(stringResource(R.string.per_transfer), settings.maxConnectionsPerTorrent, 5..500, 5) { store.set(EngineSettings::maxConnectionsPerTorrent, it) } }
        }
      }
    }
    item { ServerSettings(app) { UploadSlotsGroup(app) } }
    item {
      ServerSettings(app) {
        Group(modifier = Modifier.readable(), footer = stringResource(R.string.encryption_note)) {
          row { ChoiceRow(stringResource(R.string.encryption), listOf("prefer", "require", "disabled"), settings.encryption, { stringResource(encryptionName(it)) }, icon = R.drawable.ic_lock) { store.set(EngineSettings::encryption, it) } }
        }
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
  val whose = whoseSettingsWords(app, mayChangeSettings(app))
  val phoneOwn = phoneOwnWords(app)
  // A server's own switch asks nothing of this phone's local network.
  val isServer = app.swirl.remote.chosen.collectAsStateWithLifecycle().value != null
  ListPage(stringResource(Pane.privacy.title), back) {
    // The route, discovery, blocklists and bans are the server's while it's shown; the app's lock and backups below stay this phone's.
    if (isServer) serverSettingsNote(whose)
    routeSettings(app)
    item {
      // What can't be changed on a server shows its value without taking a touch; the note above says why.
      ServerSettings(app) {
        Group(Modifier.readable(), stringResource(R.string.peer_discovery), stringResource(R.string.discovery_note)) {
          row { SwitchRow(stringResource(R.string.dht), settings.dhtEnabled) { store.set(EngineSettings::dhtEnabled, it) } }
          row { SwitchRow(stringResource(R.string.pex), settings.pexEnabled) { store.set(EngineSettings::pexEnabled, it) } }
          row {
            SwitchRow(stringResource(R.string.lpd), settings.lpdEnabled && (isServer || settings.localNetworkRequested)) {
              if (isServer) store.set("lpdEnabled" to it) else store.set("lpdEnabled" to it, "localNetworkRequested" to (it || settings.localNetworkRequested))
            }
          }
        }
      }
    }
    blocklistSettings(app)
    if (phoneOwn != null) item("this phone") { Note(phoneOwn, Modifier.readable()) }
    item { AppLockGroup(app) }
    item { DeviceBackupGroup() }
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
  val mayChange = mayChangeSettings(app)
  // Whose settings these are, said above them; worked out here, since the list's own builder isn't composable.
  val whose = whoseSettingsWords(app, mayChange)
  ListPage(stringResource(Pane.advanced.title), back) {
    serverSettingsNote(whose)
    item {
      ServerSettings(app) {
        Group(modifier = Modifier.readable()) { row { SwitchRow(stringResource(R.string.announce_all), settings.announceToAllTiers) { app.settings.set(EngineSettings::announceToAllTiers, it) } } }
      }
    }
    item { TrackersGroup(app) }
    item { ServerSettings(app) { CheckingGroup(app) } }
    item { ServerSettings(app) { PeerConnectionsGroup(app) } }
    item { DiagnosticsGroup(app) }
    item {
      Group(Modifier.readable(), stringResource(R.string.statistics), footer = if (stats.dhtReadOnly) stringResource(R.string.dht_read_only) else null) {
        row { InfoRow(stringResource(R.string.downloaded_all_time), Format.bytes(stats.allTimeDownloaded), icon = R.drawable.ic_arrow_circle_down) }
        row { InfoRow(stringResource(R.string.uploaded_all_time), Format.bytes(stats.allTimeUploaded), icon = R.drawable.ic_arrow_circle_up) }
        row { InfoRow(stringResource(R.string.dht_nodes), Format.number(stats.dhtNodes), icon = R.drawable.ic_sign_connection) }
        row {
          InfoRow(
            stringResource(R.string.dht_nodes_families), "${Format.number(stats.dhtNodesIPv4)} · ${Format.number(stats.dhtNodesIPv6)}",
            icon = R.drawable.ic_sign_connection)
        }
        row { InfoRow(stringResource(R.string.connected_peers), Format.number(stats.connectedPeers), icon = R.drawable.ic_group) }
      }
    }
  }
}
