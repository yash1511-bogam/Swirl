package app.bitrig.swirl.store

import app.bitrig.swirl.engine.BlocklistSettings
import app.bitrig.swirl.engine.CategorySettings
import app.bitrig.swirl.engine.CloudLocation
import app.bitrig.swirl.engine.CloudSeedingSettings
import app.bitrig.swirl.engine.CloudTransferSettings
import app.bitrig.swirl.engine.DiskSettings
import app.bitrig.swirl.engine.EngineClient
import app.bitrig.swirl.engine.MobileDataRule
import app.bitrig.swirl.engine.QueueRules
import app.bitrig.swirl.engine.RouteRules
import app.bitrig.swirl.engine.TrackerSettings
import app.bitrig.swirl.engine.WatchedFolderSettings
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.booleanOrNull
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.doubleOrNull
import kotlinx.serialization.json.intOrNull

/**
 * The settings every Swirl app has. The engine keeps them; the names and usual values are those of
 * App/Model/AppSettings.swift. Change one with `SettingsStore.set(EngineSettings::listenPort, 6881)`.
 */
data class EngineSettings(val values: JsonObject = JsonObject(emptyMap())) {
  private fun primitive(key: String) = values[key] as? JsonPrimitive
  private fun flag(key: String, usual: Boolean) = primitive(key)?.booleanOrNull ?: usual
  private fun number(key: String, usual: Int) = primitive(key)?.let { it.intOrNull ?: it.doubleOrNull?.toInt() } ?: usual

  // General
  val showAddOptions get() = flag("showAddOptions", true)
  val confirmRemoval get() = flag("confirmRemoval", true)
  val startAutomatically get() = flag("startAutomatically", true)

  // Downloads
  val asksWhereToSave get() = flag("asksWhereToSave", false)
  val downloadFolderPath get() = primitive("downloadFolderPath")?.contentOrNull.orEmpty()
  val downloadCloud: CloudLocation?
    get() = (values["downloadCloud"] as? JsonObject)?.let { runCatching { EngineClient.json.decodeFromJsonElement(CloudLocation.serializer(), it) }.getOrNull() }
  /** Change them with `CategoryStore`, which also says how many transfers are in each. */
  val categories: CategorySettings
    get() = (values["categories"] as? JsonObject)?.let { runCatching { EngineClient.json.decodeFromJsonElement(CategorySettings.serializer(), it) }.getOrNull() }
      ?: CategorySettings()
  /** Reserving space, what's kept free, the folder for unfinished downloads and their ending. Change it with `SettingsStore.setDisk`. */
  val disk: DiskSettings
    get() = (values["disk"] as? JsonObject)?.let { runCatching { EngineClient.json.decodeFromJsonElement(DiskSettings.serializer(), it) }.getOrNull() } ?: DiskSettings()
  /** The buffer between downloading and uploading to the cloud, and the limit for uploads there. Change it with `SettingsStore.setCloudTransfers`. */
  val cloudTransfers: CloudTransferSettings
    get() = (values["cloudTransfers"] as? JsonObject)?.let { runCatching { EngineClient.json.decodeFromJsonElement(CloudTransferSettings.serializer(), it) }.getOrNull() }
      ?: CloudTransferSettings()
  /** Seeding from the cloud, and the monthly limit for reading from each connection. Change it with `SettingsStore.setCloudSeeding`. */
  val cloudSeeding: CloudSeedingSettings
    get() = (values["cloudSeeding"] as? JsonObject)?.let { runCatching { EngineClient.json.decodeFromJsonElement(CloudSeedingSettings.serializer(), it) }.getOrNull() }
      ?: CloudSeedingSettings()
  /** Extra trackers for new public transfers, their list's address, and numbers for paused transfers. Change it with `SettingsStore.setTrackers`. */
  val trackers: TrackerSettings
    get() = (values["trackers"] as? JsonObject)?.let { runCatching { EngineClient.json.decodeFromJsonElement(TrackerSettings.serializer(), it) }.getOrNull() }
      ?: TrackerSettings()
  /** Folders that Swirl adds torrent files and magnet links from, each with its category and what happens to the files. Change it with `setWatchedFolders`. */
  val watchedFolders: WatchedFolderSettings
    get() = (values["watchedFolders"] as? JsonObject)?.let { runCatching { EngineClient.json.decodeFromJsonElement(WatchedFolderSettings.serializer(), it) }.getOrNull() }
      ?: WatchedFolderSettings()

  // Connection
  val listenPort get() = number("listenPort", 51413)
  val randomizePort get() = flag("randomizePort", false)
  val maxConnections get() = number("maxConnections", 400)
  val maxConnectionsPerTorrent get() = number("maxConnectionsPerTorrent", 80)
  val uploadSlots get() = number("uploadSlots", 6)
  /** More upload slots than `uploadSlots` while the line has room for them. A server from before it has only the number, as the most. */
  val uploadSlotsAutomatic get() = primitive("uploadSlotsAutomatic")?.booleanOrNull ?: !values.containsKey("uploadSlots")
  val encryption get() = primitive("encryption")?.contentOrNull ?: "prefer"
  /** "tcpAndUTP", "preferUTP" or "onlyTCP": how connections to peers are made. */
  val peerTransport get() = primitive("peerTransport")?.contentOrNull ?: "tcpAndUTP"
  /** Opens the listening port on the router. Like Local Peer Discovery, it waits for the local network step. */
  val portMapping get() = flag("portMapping", true)
  /** While Swirl may only use the VPN, asks the VPN's own server for a port by NAT-PMP. */
  val portMappingInVPN get() = flag("portMappingInVPN", false)

  // Bandwidth, in KB/s
  val downloadLimitEnabled get() = flag("downloadLimitEnabled", false)
  val downloadLimit get() = number("downloadLimit", 5_000)
  val uploadLimitEnabled get() = flag("uploadLimitEnabled", false)
  val uploadLimit get() = number("uploadLimit", 1_000)
  val alternativeDownloadLimit get() = number("alternativeDownloadLimit", 500)
  val alternativeUploadLimit get() = number("alternativeUploadLimit", 50)
  val alternativeSpeedsEnabled get() = flag("alternativeSpeedsEnabled", false)
  val alternativeSpeedsFromSchedule get() = flag("alternativeSpeedsFromSchedule", false)
  val scheduleEnabled get() = flag("scheduleEnabled", false)
  /** Minutes after midnight. */
  val scheduleStart get() = number("scheduleStart", 9 * 60)
  val scheduleEnd get() = number("scheduleEnd", 17 * 60)
  /** 1 is Sunday and 7 is Saturday. */
  val scheduleDays: Set<Int>
    get() = (values["scheduleDays"] as? JsonArray)?.mapNotNull { (it as? JsonPrimitive)?.intOrNull }?.toSet() ?: setOf(2, 3, 4, 5, 6)

  // Queue
  val maxActiveDownloads get() = number("maxActiveDownloads", 5)
  val maxActiveSeeds get() = number("maxActiveSeeds", 10)
  val maxActiveTorrents get() = number("maxActiveTorrents", 15)
  val ratioLimitEnabled get() = flag("ratioLimitEnabled", false)
  val ratioLimit get() = primitive("ratioLimit")?.doubleOrNull ?: 2.0
  val seedTimeLimitEnabled get() = flag("seedTimeLimitEnabled", false)
  val seedTimeLimitMinutes get() = number("seedTimeLimitMinutes", 24 * 60)
  /** Super seeding starts by itself while Swirl is the only seed of a public torrent (BEP 16). */
  val superSeedsAutomatically get() = flag("superSeedsAutomatically", true)
  /** Swirl finds the upload speed at which uploads start to slow downloads down, and stays below it. */
  val findsUploadSpeed get() = flag("findsUploadSpeed", false)
  /** Slow transfers, the order of seeds, time plans and conditions, as one value. Change it with `QueueStore.change`. */
  val queue: QueueRules
    get() = (values["queue"] as? JsonObject)?.let { runCatching { EngineClient.json.decodeFromJsonElement(QueueRules.serializer(), it) }.getOrNull() } ?: QueueRules()
  /** "Only Wi-Fi" and "pause on low battery", which are conditions of the engine now. */
  val onlyWifi get() = queue.conditions.mobileData.kind == MobileDataRule.Kind.never
  val pausesOnLowBattery get() = queue.conditions.minimumBattery != null

  // Privacy
  val dhtEnabled get() = flag("dhtEnabled", true)
  val pexEnabled get() = flag("pexEnabled", true)
  val lpdEnabled get() = flag("lpdEnabled", true)
  val localNetworkRequested get() = flag("localNetworkRequested", false)
  /** No app name, version, port or local discovery, and an ID of its own for each torrent. */
  val lessToRecognize get() = flag("lessToRecognize", false)
  /** Which way each kind of traffic goes. Proxy passwords are never in it: they go to the engine's encrypted store with `route.setProxy`. */
  val route: RouteRules
    get() = (values["route"] as? JsonObject)?.let { runCatching { EngineClient.json.decodeFromJsonElement(RouteRules.serializer(), it) }.getOrNull() } ?: RouteRules()
  /** Blocklists, how often they load, servers checked too, and the rules for clients that only take. Lists change with `blocklist.*` calls. */
  val blocklists: BlocklistSettings
    get() = (values["blocklists"] as? JsonObject)?.let { runCatching { EngineClient.json.decodeFromJsonElement(BlocklistSettings.serializer(), it) }.getOrNull() }
      ?: BlocklistSettings()

  // Appearance
  /** "system", "light" or "dark". */
  val appearance get() = primitive("appearance")?.contentOrNull ?: "system"
  val compactRows get() = flag("compactRows", false)
  /** The live update in the status bar and on the lock screen. */
  val showLiveActivity get() = flag("showLiveActivity", true)
  /** Face, fingerprint or the device's code before the app's screens show. See system/AppLock.kt. */
  val locksApp get() = flag("locksApp", false)

  // Notifications
  val notifyOnCompletion get() = flag("notifyOnCompletion", true)
  val playCompletionSound get() = flag("playCompletionSound", true)
  val notifyOnErrors get() = flag("notifyOnErrors", true)

  val widgetsIncludeCompleted get() = flag("widgetsIncludeCompleted", true)

  // Sleep
  /** "transferring", "seeding" or "never": when the processor and Wi-Fi are kept awake while the screen is off. */
  val keepAwake get() = primitive("keepAwake")?.contentOrNull ?: "transferring"
  /** On battery, kept awake only while more than this is left, in percent: 0 is down to the end, 100 never. */
  val keepAwakeBatteryLevel get() = number("keepAwakeBatteryLevel", 20)

  val announceToAllTiers get() = flag("announceToAllTiers", true)
  /** Reads finished downloads again from time to time and downloads what's damaged once more. */
  val regularChecks get() = flag("regularChecks", false)
  /** Days between regular checks: 7, 30 or 90. */
  val regularCheckDays get() = number("regularCheckDays", 30)

  // Backups (`BackupStore`)
  /** A copy of the library every `backupInterval` days when something changed. */
  val backsUpAutomatically get() = flag("backsUpAutomatically", true)
  /** Days, from 1 to 30. */
  val backupInterval get() = number("backupInterval", 1)
  /** How many automatic copies are kept, from 1 to 50. */
  val backupCopies get() = number("backupCopies", 5)
  /** Where they go. Empty is the app's own folder. */
  val backupFolderPath get() = primitive("backupFolderPath")?.contentOrNull.orEmpty()
}
