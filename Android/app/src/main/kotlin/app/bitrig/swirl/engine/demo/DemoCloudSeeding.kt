package app.bitrig.swirl.engine.demo

import app.bitrig.swirl.engine.Activity
import app.bitrig.swirl.engine.CloudSeedingEstimate
import app.bitrig.swirl.engine.CloudSeedingSettings
import app.bitrig.swirl.engine.CloudSeedingStatus
import app.bitrig.swirl.engine.EngineClient
import app.bitrig.swirl.engine.Torrent
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject

/**
 * Seeding from the cloud for debug builds, the way the engine says it: a transfer to the cloud's `cloudSeeding` with every
 * update, and `cloudSeeding.estimate` for the page that turns it on.
 */
internal object DemoCloudSeeding {
  fun settings(values: Map<String, JsonElement>): CloudSeedingSettings =
    (values["cloudSeeding"] as? JsonObject)?.let { runCatching { EngineClient.json.decodeFromJsonElement(CloudSeedingSettings.serializer(), it) }.getOrNull() }
      ?: CloudSeedingSettings()

  /** What a transfer to the cloud shares: what waits on the device while it downloads, and with seeding from the cloud what's there. */
  fun status(torrent: Torrent, settings: CloudSeedingSettings): CloudSeedingStatus? {
    if (torrent.destination == null) return null
    val pieces = (torrent.totalSize / (4L shl 20)).toInt().coerceAtLeast(1)
    val fromDevice = if (torrent.activity == Activity.downloading) (pieces / 40).coerceAtLeast(1) else 0
    val arrived = if (settings.isOn) (pieces * (torrent.sending?.progress ?: torrent.progress)).toInt() else 0
    val isRunning = torrent.activity == Activity.downloading || torrent.activity == Activity.seeding
    return CloudSeedingStatus(
      isOn = settings.isOn, offered = if (isRunning) (fromDevice + arrived).coerceAtMost(pieces) else 0, pieces = pieces, fromDevice = if (isRunning) fromDevice else 0,
      readThisMonth = if (settings.isOn) 3_400_000_000 else 0, monthlyLimit = settings.monthlyLimit.takeIf { it > 0 })
  }

  /** About what seeding the transfers to the cloud to their goals would read. */
  fun estimate(torrents: List<Torrent>): JsonElement {
    val cloud = torrents.filter { it.destination != null }
    val reading = cloud.sumOf { ((it.ratioLimit?.takeIf { goal -> goal > 0 } ?: 1.0) * it.wantedSize - it.uploadedTotal).toLong().coerceAtLeast(0) }
    return EngineClient.json.encodeToJsonElement(CloudSeedingEstimate.serializer(), CloudSeedingEstimate(cloud.size, cloud.sumOf { it.wantedSize }, reading))
  }
}
