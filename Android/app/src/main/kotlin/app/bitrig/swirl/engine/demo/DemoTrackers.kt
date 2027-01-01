package app.bitrig.swirl.engine.demo

import app.bitrig.swirl.engine.EngineClient
import app.bitrig.swirl.engine.EngineException
import app.bitrig.swirl.engine.ExtraTrackerList
import app.bitrig.swirl.engine.Torrent
import app.bitrig.swirl.engine.Tracker
import app.bitrig.swirl.engine.TrackerSettings
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.jsonPrimitive

/** The bridge's "trackers." methods for debug builds without the engine, as Docs/MOBILE.md describes them. */
internal object DemoTrackers {
  fun answer(method: String, args: JsonObject, torrents: List<Torrent>, trackers: MutableMap<String, List<Tracker>>, settings: Map<String, JsonElement>): JsonElement {
    val json = EngineClient.json
    return when (method) {
      "trackers.replace" -> {
        val old = args.text("old")
        val new = args.text("new")
        var changed = 0
        for (torrent in torrents) {
          val list = trackers.getOrPut(torrent.id) { DemoData.trackers(torrent) }
          if (list.none { it.url == old }) continue
          trackers[torrent.id] = list.map { if (it.url == old) Tracker(new, it.tier, Tracker.State.updating) else it }
          changed += 1
        }
        JsonObject(mapOf("changed" to JsonPrimitive(changed)))
      }
      "trackers.extraList" -> json.encodeToJsonElement(ExtraTrackerList.serializer(), sample(address(settings)))
      "trackers.updateExtraList" -> json.encodeToJsonElement(ExtraTrackerList.serializer(), sample(args.text("address").ifEmpty { address(settings) }))
      else -> throw EngineException(null, "The sample engine doesn’t know $method.", "unknownMethod")
    }
  }

  private fun address(settings: Map<String, JsonElement>) =
    (settings["trackers"] as? JsonObject)?.let { runCatching { EngineClient.json.decodeFromJsonElement(TrackerSettings.serializer(), it) }.getOrNull() }?.listAddress.orEmpty()

  /** A list that was fetched an hour ago, or none without an address. */
  private fun sample(address: String) = if (address.isEmpty()) ExtraTrackerList() else ExtraTrackerList(
    address, listOf("udp://tracker.opentrackr.org:1337/announce", "udp://open.demonii.com:1337/announce", "https://tracker.example.org/announce"),
    updated = System.currentTimeMillis() / 1000.0 - 3_600, tried = System.currentTimeMillis() / 1000.0 - 3_600)

  private fun JsonObject.text(key: String) = this[key]?.jsonPrimitive?.contentOrNull.orEmpty()
}
