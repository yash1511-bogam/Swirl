package app.bitrig.swirl.engine.demo

import app.bitrig.swirl.engine.*
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.booleanOrNull
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.jsonPrimitive

/**
 * Renaming, moving, copying, links, searching, space and keeping folders in step in the sample engine, for debug builds, as
 * Engine+CloudManage.swift answers them. Nothing is sent anywhere: the sample connection's files only change in memory.
 */
internal class DemoCloudManage(
  private val send: (String, String) -> Unit,
  private val items: () -> List<CloudItem>,
  private val change: (List<CloudItem>) -> Unit,
) {
  private val json = EngineClient.json
  private var pairs = listOf<SyncPairInfo>()

  companion object {
    val methods = setOf("cloud.capabilities", "cloud.rename", "cloud.move", "cloud.copy", "cloud.space", "cloud.share", "cloud.search")
    private val lifetimes = listOf(NamedChoice("unlimited", "Until removed"), NamedChoice("day", "One day"), NamedChoice("week", "Seven days"), NamedChoice("month", "30 days"))
    private val directions = listOf(NamedChoice("upload", "From this device to the cloud"), NamedChoice("download", "From the cloud to this device"))
    private val schedules = listOf(NamedChoice("manual", "Only by hand"), NamedChoice("hourly", "Every hour"), NamedChoice("everySixHours", "Every six hours"), NamedChoice("daily", "Every day"))
  }

  fun sendState() = send("sync", json.encodeToString(SyncState.serializer(), SyncState(pairs, hasTrash = false, directions = directions, schedules = schedules)))

  private fun JsonObject.text(key: String) = this[key]?.jsonPrimitive?.contentOrNull.orEmpty()
  private fun JsonObject.flag(key: String) = this[key]?.jsonPrimitive?.booleanOrNull
  private fun JsonObject.texts(key: String) = (this[key] as? JsonArray)?.mapNotNull { it.jsonPrimitive.contentOrNull }.orEmpty().ifEmpty { listOf(text("path")) }

  private fun parent(path: String) = path.substringBeforeLast('/', "")
  private fun join(folder: String, name: String) = if (folder.isEmpty()) name else "$folder/$name"
  private fun taken(path: String) = items().any { it.path.equals(path, ignoreCase = true) }
  private fun found(path: String) = items().firstOrNull { it.path == path } ?: throw EngineException(null, "“${path.substringAfterLast('/')}” no longer exists.", "notFound")
  private fun exists(name: String): Nothing = throw EngineException(null, "There’s already something named “$name” here.", "alreadyExists")

  /** The item and everything in it, somewhere else. */
  private fun moved(item: CloudItem, to: String) = items().filter { it.path == item.path || it.path.startsWith(item.path + "/") }.map { it.copy(path = to + it.path.removePrefix(item.path)) }

  fun answer(method: String, args: JsonObject): JsonElement {
    when (method) {
      "cloud.capabilities" -> return json.encodeToJsonElement(
        CloudCapabilities.serializer(), CloudCapabilities(listOf("rename", "move", "copy", "space", "share", "search", "shareFolders", "trash"), lifetimes))
      "cloud.rename" -> {
        val item = found(args.text("path"))
        val target = join(parent(item.path), args.text("name").trim())
        if (target != item.path && taken(target) && !target.equals(item.path, ignoreCase = true)) exists(target.substringAfterLast('/'))
        val inside = moved(item, target)
        change(items().filter { it.path != item.path && !it.path.startsWith(item.path + "/") } + inside)
        return json.encodeToJsonElement(CloudItem.serializer(), inside.first { it.path == target })
      }
      "cloud.move", "cloud.copy" -> {
        val folder = if (method == "cloud.move") args.text("folder") else (args["to"] as? JsonObject)?.text("path").orEmpty()
        val chosen = args.texts("paths").map(::found)
        val made = chosen.map { item ->
          if (item.isFolder && (folder == item.path || folder.startsWith(item.path + "/"))) throw EngineException(null, "A folder can’t be moved or copied into itself.", "intoItself")
          val target = join(folder, item.name)
          if (method == "cloud.move" && target == item.path) return@map listOf(item)
          if (taken(target)) exists(item.name)
          moved(item, target)
        }.flatten()
        val kept = if (method == "cloud.move") items().filter { old -> chosen.none { old.path == it.path || old.path.startsWith(it.path + "/") } } else items()
        change(kept.filter { old -> made.none { it.path == old.path } } + made)
        return if (method == "cloud.move") json.encodeToJsonElement(CloudItems.serializer(), CloudItems(made))
        else json.encodeToJsonElement(CopyOutcome.serializer(), CopyOutcome(atService = chosen.size))
      }
      "cloud.space" -> return json.encodeToJsonElement(CloudSpace.serializer(), CloudSpace(total = 2_000_000_000_000, used = 734_003_200_000, free = 1_265_996_800_000, summary = "1.27 TB free of 2 TB"))
      "cloud.share" -> return EngineClient.json("url" to "https://example.com/s/${found(args.text("path")).path.hashCode().toUInt().toString(16)}")
      "cloud.search" -> {
        val folder = args.text("path")
        val text = args.text("text").trim()
        val inside = items().filter { (folder.isEmpty() || it.path.startsWith("$folder/")) && it.name.contains(text, ignoreCase = true) }
        return json.encodeToJsonElement(CloudItems.serializer(), CloudItems(inside.take(500)))
      }
      "sync.add" -> {
        val pair = SyncPairInfo(
          id = "sync-${pairs.size + 1}-${System.nanoTime() % 100_000}", folder = args.text("folder"), name = args.text("folder").substringAfterLast('/'),
          location = CloudLocation(args.text("id"), args.text("path")), direction = args.text("direction").ifEmpty { "upload" },
          replacesChanged = args.flag("replacesChanged") ?: false, mirrorsDeletions = args.flag("mirrorsDeletions") ?: false,
          includesHidden = args.flag("includesHidden") ?: false, schedule = args.text("schedule").ifEmpty { "manual" })
        pairs = pairs + pair
        sendState()
        return EngineClient.json("sync" to pair.id)
      }
      "sync.update" -> update(args.text("sync")) {
        it.copy(
          replacesChanged = args.flag("replacesChanged") ?: it.replacesChanged, mirrorsDeletions = args.flag("mirrorsDeletions") ?: it.mirrorsDeletions,
          includesHidden = args.flag("includesHidden") ?: it.includesHidden, schedule = args.text("schedule").ifEmpty { it.schedule }, plan = null)
      }
      "sync.remove" -> pairs = pairs.filter { it.id != args.text("sync") }
      "sync.preview" -> update(args.text("sync")) { pair ->
        val files = items().filter { !it.isFolder && (pair.location.path.isEmpty() || it.path.startsWith(pair.location.path + "/")) }
        val steps = files.take(3).map { SyncStepInfo(it.path.removePrefix(pair.location.path).removePrefix("/"), "New, or missing at the destination") }
        pair.copy(plan = SyncPlanInfo(copies = steps, copyCount = steps.size, unchanged = (files.size - steps.size).coerceAtLeast(0), bytes = files.take(3).sumOf { it.size ?: 0 }, hasWork = steps.isNotEmpty(), total = "To copy: ${files.take(3).sumOf { it.size ?: 0 } / 1_000_000} MB"))
      }
      "sync.run" -> update(args.text("sync")) {
        it.copy(plan = null, lastRun = DemoData.now(), lastResult = "Copied: ${it.plan?.copyCount ?: 0} · Replaced: 0 · Deleted: 0", lastFailed = false)
      }
      "sync.cancel" -> update(args.text("sync")) { it.copy(isRunning = false, progress = null) }
      else -> throw EngineException(null, "The sample engine doesn’t know $method.", "unknownMethod")
    }
    sendState()
    return JsonNull
  }

  private fun update(id: String, change: (SyncPairInfo) -> SyncPairInfo) {
    pairs = pairs.map { if (it.id == id) change(it) else it }
  }
}
