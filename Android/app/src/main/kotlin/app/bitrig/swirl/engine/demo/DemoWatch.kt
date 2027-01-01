package app.bitrig.swirl.engine.demo

import app.bitrig.swirl.engine.*
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.jsonPrimitive

/**
 * The `watch.` methods of the sample engine, for debug builds, as Engine+WatchedFolders.swift answers them. A torrent or ".magnet"
 * file in a watched folder becomes a sample transfer once, by its name, and stays where it is. Nothing is read or parsed.
 */
internal class DemoWatch(private val send: (String, String) -> Unit, private val add: (String) -> Unit) {
  private val json = EngineClient.json
  private val seen = mutableMapOf<String, MutableSet<String>>()
  private val added = mutableMapOf<String, Int>()
  private var statuses = mapOf<String, WatchStatus>()

  private fun JsonObject.text(key: String) = this[key]?.jsonPrimitive?.contentOrNull.orEmpty()

  fun answer(method: String, args: JsonObject): JsonElement {
    val folder = args.text("folder")
    return when (method) {
      "watch.plan" -> {
        val known = seen.getOrPut(folder) { mutableSetOf() }
        val entries = (args["entries"] as? JsonArray).orEmpty().mapNotNull { runCatching { json.decodeFromJsonElement(WatchEntry.serializer(), it) }.getOrNull() }
        val ready = entries.filter { it.path !in known && (it.path.endsWith(".torrent", ignoreCase = true) || it.path.endsWith(".magnet", ignoreCase = true)) }
        json.encodeToJsonElement(WatchPlan.serializer(), WatchPlan(ready.take(100), waiting = (ready.size - 100).coerceAtLeast(0)))
      }
      "watch.take" -> {
        val entry = args["entry"]?.let { runCatching { json.decodeFromJsonElement(WatchEntry.serializer(), it) }.getOrNull() }
          ?: throw EngineException(null, "Missing or wrong value: entry", "missing")
        seen.getOrPut(folder) { mutableSetOf() } += entry.path
        val name = entry.path.substringAfterLast('/').substringBeforeLast('.')
        add(name)
        added[folder] = (added[folder] ?: 0) + 1
        json.encodeToJsonElement(WatchTaken.serializer(), WatchTaken(WatchAction("leave"), added = name))
      }
      "watch.done" -> JsonNull
      "watch.report" -> {
        val status = WatchStatus(lastLook = System.currentTimeMillis() / 1000.0, problem = args.text("problem").ifEmpty { null }, added = added[folder] ?: 0)
        statuses = statuses + (folder to status)
        send("watchedFolders", json.encodeToString(WatchState.serializer(), WatchState(statuses)))
        JsonNull
      }
      else -> throw EngineException(null, "The sample engine doesn’t know $method.", "unknownMethod")
    }
  }
}
