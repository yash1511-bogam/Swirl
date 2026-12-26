package app.bitrig.swirl.store

import app.bitrig.swirl.engine.CloudLocation
import app.bitrig.swirl.engine.EngineClient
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

  // Connection
  val listenPort get() = number("listenPort", 51413)
  val randomizePort get() = flag("randomizePort", false)
  val maxConnections get() = number("maxConnections", 400)
  val maxConnectionsPerTorrent get() = number("maxConnectionsPerTorrent", 80)
  val uploadSlots get() = number("uploadSlots", 6)
  val encryption get() = primitive("encryption")?.contentOrNull ?: "prefer"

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

  // Privacy
  val dhtEnabled get() = flag("dhtEnabled", true)
  val pexEnabled get() = flag("pexEnabled", true)
  val lpdEnabled get() = flag("lpdEnabled", true)
  val localNetworkRequested get() = flag("localNetworkRequested", false)

  // Appearance
  /** "system", "light" or "dark". */
  val appearance get() = primitive("appearance")?.contentOrNull ?: "system"
  val compactRows get() = flag("compactRows", false)
  /** The live update in the status bar and on the lock screen. */
  val showLiveActivity get() = flag("showLiveActivity", true)

  // Notifications
  val notifyOnCompletion get() = flag("notifyOnCompletion", true)
  val playCompletionSound get() = flag("playCompletionSound", true)
  val notifyOnErrors get() = flag("notifyOnErrors", true)

  val widgetsIncludeCompleted get() = flag("widgetsIncludeCompleted", true)
  val announceToAllTiers get() = flag("announceToAllTiers", true)
}
