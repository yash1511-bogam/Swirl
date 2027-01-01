package app.bitrig.swirl.engine.demo

import app.bitrig.swirl.engine.AddressBan
import app.bitrig.swirl.engine.BanList
import app.bitrig.swirl.engine.BlocklistListState
import app.bitrig.swirl.engine.BlocklistSettings
import app.bitrig.swirl.engine.BlocklistSource
import app.bitrig.swirl.engine.BlocklistState
import app.bitrig.swirl.engine.EngineClient
import app.bitrig.swirl.engine.EngineException
import java.net.URI
import java.util.UUID
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.booleanOrNull
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.jsonPrimitive

/** The engine's `blocklist.*` and `ban.*` methods for debug builds, with lists that load at once and two bans. In English, as samples are. */
internal class DemoBlocklists(
  private val settings: () -> Map<String, JsonElement>,
  private val save: (Map<String, JsonElement>) -> Unit,
  private val changed: () -> Unit,
) {
  private val json = EngineClient.json
  private fun now() = System.currentTimeMillis() / 1000.0
  private val loaded = mutableMapOf<String, BlocklistListState>()
  private var revision = 1
  private var bans = listOf(
    AddressBan("203.0.113.41", "corruptData", "Sent data that was wrong", now() - 3_600, now() + 82_800, 1, "Big Buck Bunny"),
    AddressBan("198.51.100.7", "byHand", "Banned by you", now() - 86_400, null, 0, null),
  )

  private fun current() = (settings()["blocklists"] as? JsonObject)?.let { runCatching { json.decodeFromJsonElement(BlocklistSettings.serializer(), it) }.getOrNull() }
    ?: BlocklistSettings()

  private fun store(new: BlocklistSettings) {
    save(settings() + ("blocklists" to json.encodeToJsonElement(BlocklistSettings.serializer(), new)))
    changed()
  }

  private fun JsonObject.text(key: String) = this[key]?.jsonPrimitive?.contentOrNull.orEmpty()

  /** As `statistics.blocklist`: the ranges of the lists that are on. */
  fun state(): BlocklistState {
    val lists = current().lists
    val ranges = lists.filter { it.isEnabled }.sumOf { loaded[it.id]?.entries ?: 0 } * 9 / 10
    return BlocklistState(
      lists.map { loaded[it.id] ?: BlocklistListState(it.id) }, ipv4Ranges = ranges, ipv6Ranges = ranges / 40,
      bans = bans.count { (it.ends ?: Double.MAX_VALUE) > now() }, bansRevision = revision)
  }

  fun answer(method: String, args: JsonObject): JsonElement {
    val options = current()
    when (method) {
      "blocklist.add" -> {
        val url = args.text("url").trim()
        if (!url.startsWith("http://") && !url.startsWith("https://")) throw EngineException(null, "Missing or wrong value: url", "missing")
        val id = UUID.randomUUID().toString().uppercase()
        loaded[id] = BlocklistListState(id, entries = 241_350, updated = now(), nextUpdate = now() + 86_400)
        store(options.copy(lists = options.lists + BlocklistSource(id, args.text("name").ifBlank { runCatching { URI(url).host }.getOrNull() ?: url }, url)))
      }
      "blocklist.import" -> {
        val id = UUID.randomUUID().toString().uppercase()
        loaded[id] = BlocklistListState(id, entries = 1_204, updated = now())
        store(options.copy(lists = options.lists + BlocklistSource(id, args.text("name").ifBlank { "Imported list" })))
        return EngineClient.json("id" to id, "entries" to 1_204)
      }
      "blocklist.remove" -> store(options.copy(lists = options.lists.filter { it.id != args.text("id") }))
      "blocklist.setEnabled" -> {
        val on = args["on"]?.jsonPrimitive?.booleanOrNull ?: true
        store(options.copy(lists = options.lists.map { if (it.id == args.text("id")) it.copy(isEnabled = on) else it }))
      }
      "blocklist.update" -> {
        for (list in options.lists.filter { !it.isImported }) loaded[list.id] = (loaded[list.id] ?: BlocklistListState(list.id, entries = 241_350)).copy(updated = now())
        changed()
      }
      "ban.list" -> return json.encodeToJsonElement(BanList.serializer(), BanList(bans.filter { (it.ends ?: Double.MAX_VALUE) > now() }.sortedByDescending { it.started }))
      "ban.add" -> {
        val host = args.text("host")
        if (host.isBlank()) throw EngineException(null, "Missing or wrong value: host", "missing")
        val forADay = args["forADay"]?.jsonPrimitive?.booleanOrNull ?: false
        bans = bans.filter { it.address != host } + AddressBan(host, "byHand", "Banned by you", now(), if (forADay) now() + 86_400 else null)
        revision++
        changed()
      }
      "ban.lift" -> {
        bans = bans.filter { it.address != args.text("host") }
        revision++
        changed()
      }
      "ban.liftAll" -> {
        bans = emptyList()
        revision++
        changed()
      }
      else -> throw EngineException(null, "The sample engine doesn’t know $method.", "unknownMethod")
    }
    return JsonNull
  }
}
