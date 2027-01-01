package app.bitrig.swirl.engine.demo

import app.bitrig.swirl.engine.*
import kotlinx.serialization.builtins.ListSerializer
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.booleanOrNull
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.intOrNull
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import java.util.Calendar
import java.util.UUID

/** The `category.*` methods of the sample engine: everything in memory, with batches that finish at once. */
internal class DemoCategories(
  private val send: (String, String) -> Unit,
  private val torrents: () -> List<Torrent>,
  private val change: (Collection<String>, (Torrent) -> Torrent) -> Unit,
) {
  private val json = EngineClient.json
  private var settings = CategorySettings(
    categories = listOf(
      TransferCategory("films", "Films", colour = "blue", naming = "{name} ({year})", afterwards = AfterwardsActions(unpack = UnpackPlace(beside = true), notifies = true)),
      TransferCategory("linux", "Linux", colour = "orange", seeding = SeedingGoals(ratio = 2.0), whenGoalReached = "remove"),
      TransferCategory("music", "Music", colour = "purple", skip = FileSkipRules(endings = listOf("nfo", "m3u"))),
    ),
    rules = listOf(
      CategoryRule("r-linux", category = "linux", conditions = listOf(CategoryCondition("name", match = TextMatch("containsAnyWord", "ubuntu fedora debian")))),
      CategoryRule("r-films", category = "films", conditions = listOf(CategoryCondition("kind", JsonPrimitive("video")))),
    ),
  )
  private var batches = listOf<BatchStatus>()
  /** What each batch changed, to put it back. */
  private val before = mutableMapOf<String, List<Torrent>>()

  fun sendState() {
    val counts = torrents().mapNotNull { it.category }.filter { settings.category(it) != null }.groupingBy { it }.eachCount()
    send("categories", json.encodeToString(CategoriesState.serializer(), CategoriesState(settings, counts, batches)))
  }

  private fun edit(update: (CategorySettings) -> CategorySettings): JsonElement {
    settings = update(settings).let { s -> s.copy(rules = s.rules.filter { rule -> s.category(rule.category) != null }, fallback = s.fallback?.takeIf { s.category(it) != null }) }
    sendState()
    return JsonNull
  }

  private fun <T> List<T>.moving(index: Int, to: Int): List<T> {
    if (index < 0) return this
    val list = toMutableList()
    val item = list.removeAt(index)
    list.add(to.coerceIn(0, list.size), item)
    return list
  }

  private fun JsonObject.text(key: String) = this[key]?.jsonPrimitive?.contentOrNull
  private fun JsonObject.ids() = this["ids"]?.jsonArray?.map { it.jsonPrimitive.content } ?: listOfNotNull(text("id"))
  private fun JsonObject.texts(key: String) = this[key]?.jsonArray?.map { it.jsonPrimitive.content }.orEmpty()

  fun answer(method: String, args: JsonObject): JsonElement = when (method) {
    "category.list" -> json.encodeToJsonElement(CategoriesState.serializer(), CategoriesState(settings, batches = batches))
    "category.add" -> {
      val new = TransferCategory(UUID.randomUUID().toString(), args.text("name")?.takeIf { it.isNotBlank() } ?: "New Category")
      edit { it.copy(categories = it.categories + new) }
      json.encodeToJsonElement(TransferCategory.serializer(), new)
    }
    "category.save" -> {
      val category = json.decodeFromJsonElement(TransferCategory.serializer(), args["category"]!!)
      edit { s -> s.copy(categories = if (s.categories.any { it.id == category.id }) s.categories.map { if (it.id == category.id) category else it } else s.categories + category) }
    }
    "category.remove" -> {
      val id = args.text("id")
      change(torrents().filter { it.category == id }.map { it.id }) { it.copy(category = null) }
      edit { s -> s.copy(categories = s.categories.filter { it.id != id }) }
    }
    "category.reorder" -> edit { s -> s.copy(categories = s.categories.moving(s.categories.indexOfFirst { it.id == args.text("id") }, args["to"]?.jsonPrimitive?.intOrNull ?: 0)) }
    "category.saveRule" -> {
      val rule = json.decodeFromJsonElement(CategoryRule.serializer(), args["rule"]!!)
      edit { s -> s.copy(rules = if (s.rules.any { it.id == rule.id }) s.rules.map { if (it.id == rule.id) rule else it } else s.rules + rule) }
    }
    "category.removeRule" -> edit { s -> s.copy(rules = s.rules.filter { it.id != args.text("id") }) }
    "category.reorderRule" -> edit { s -> s.copy(rules = s.rules.moving(s.rules.indexOfFirst { it.id == args.text("id") }, args["to"]?.jsonPrimitive?.intOrNull ?: 0)) }
    "category.setFallback" -> edit { it.copy(fallback = args.text("id")) }
    "category.setSkip" -> edit { it.copy(skip = json.decodeFromJsonElement(FileSkipRules.serializer(), args["skip"]!!)) }
    "category.replace" -> edit { json.decodeFromJsonElement(CategorySettings.serializer(), args["settings"]!!) }
    "category.preview" -> {
      val draft = args["settings"]?.let { json.decodeFromJsonElement(CategorySettings.serializer(), it) } ?: settings
      val tried = args.text("rule")
      json.encodeToJsonElement(ListSerializer(CategoryPreview.serializer()), torrents().map { t ->
        val rule = draft.rules.firstOrNull { it.isEnabled && draft.category(it.category) != null && fits(it, t) }
        val proposed = rule?.category ?: draft.fallback
        CategoryPreview(t.id, t.name, t.category, proposed, rule?.id, tried != null && rule?.id == tried, changes = t.category != proposed)
      })
    }
    "category.previewName" -> {
      val pattern = args.text("pattern").orEmpty()
      val year = Calendar.getInstance().get(Calendar.YEAR).toString()
      JsonObject(torrents().filter { it.id in args.ids() }.associate { t ->
        val category = settings.category(args.text("category") ?: t.category)?.name.orEmpty()
        t.id to JsonPrimitive(pattern.replace("{name}", t.name).replace("{category}", category).replace("{year}", year).replace("{tracker}", t.trackerHosts.firstOrNull().orEmpty()))
      })
    }
    "category.suggest" -> EngineClient.json("decision" to "none")
    "category.assign" -> {
      val id = args.text("category")?.takeIf { settings.category(it) != null }
      batch(args.ids()) { it.copy(category = id) }
    }
    "category.relabel" -> {
      val adding = args.texts("adding")
      val removing = args.texts("removing")
      batch(args.ids()) { t -> t.copy(labels = (t.labels - removing.toSet() + adding).distinct()) }
    }
    "category.moveTransfers" -> {
      val folder = args.text("folder").orEmpty()
      batch(args.ids(), movesFiles = true) { it.copy(savePath = folder) }
    }
    "category.change" -> {
      val change = args["change"]?.jsonObject ?: JsonObject(emptyMap())
      val category = change["category"]?.jsonObject?.get("id")?.jsonPrimitive?.contentOrNull
      val clears = change["category"] != null && category == null
      val priority = change["priority"]?.jsonPrimitive?.intOrNull
      val folder = change["folder"]?.jsonPrimitive?.contentOrNull
      val sequential = change["sequential"]?.jsonPrimitive?.booleanOrNull
      val replaced = change["labels"]?.jsonArray?.map { it.jsonPrimitive.content }
      val adding = change["addLabels"]?.jsonArray?.map { it.jsonPrimitive.content }.orEmpty()
      val removing = change["removeLabels"]?.jsonArray?.map { it.jsonPrimitive.content }.orEmpty().toSet()
      batch(args.ids(), movesFiles = folder != null) { t ->
        t.copy(
          category = if (clears) null else category ?: t.category, priority = priority ?: t.priority, savePath = folder ?: t.savePath,
          isSequential = sequential ?: t.isSequential, labels = ((replaced ?: t.labels) - removing + adding).distinct())
      }
    }
    "category.undo" -> {
      val id = args.text("batch")
      val previous = id?.let { before.remove(it) }.orEmpty().associateBy { it.id }
      if (previous.isNotEmpty()) {
        change(previous.keys) { previous[it.id] ?: it }
        batches = batches.map { if (it.id == id) it.copy(canUndo = false) else it } + BatchStatus(UUID.randomUUID().toString(), previous.size, previous.size, isFinished = true, undoes = id)
        sendState()
      }
      JsonNull
    }
    "category.cancel" -> JsonNull
    "category.dismiss" -> {
      change(args.ids()) { t -> t.copy(afterwards = t.afterwards?.takeIf { it.step != null }?.copy(problems = emptyList())) }
      JsonNull
    }
    else -> throw EngineException(null, "The sample engine doesn’t know $method.", "unknownMethod")
  }

  /** Changes them at once, and keeps what they were like. */
  private fun batch(ids: List<String>, movesFiles: Boolean = false, update: (Torrent) -> Torrent): JsonElement {
    val id = UUID.randomUUID().toString()
    val chosen = torrents().filter { it.id in ids }
    before[id] = chosen
    change(chosen.map { it.id }, update)
    val failures = (ids - chosen.map { it.id }.toSet()).associateWith { "The transfer was removed." }
    batches = (batches + BatchStatus(id, ids.size, ids.size, failures, isFinished = true, canUndo = chosen.isNotEmpty(), movesFiles = movesFiles)).takeLast(10)
    sendState()
    return EngineClient.json("batch" to id)
  }

  /** Enough of the engine's rules for the samples: what's known without the files. */
  private fun fits(rule: CategoryRule, t: Torrent): Boolean {
    val results = rule.conditions.map { condition ->
      when (condition.type) {
        "tracker" -> condition.text?.lowercase()?.let { host -> t.trackerHosts.any { it == host || it.endsWith(".$host") } } ?: false
        "name" -> condition.match?.let { matches(it, t.name) } ?: false
        "size" -> t.wantedSize >= (condition.atLeast ?: 0) && t.wantedSize <= (condition.atMost ?: Long.MAX_VALUE)
        "private" -> (condition.value as? JsonPrimitive)?.booleanOrNull == t.isPrivate
        "kind" -> condition.text == "video" && Regex("(?i)\\b(1080p|2160p|720p|film|movie)\\b").containsMatchIn(t.name)
        else -> false
      }
    }
    return results.isNotEmpty() && if (rule.needsAll) results.all { it } else results.any { it }
  }

  private fun matches(match: TextMatch, name: String): Boolean {
    val text = match.text.lowercase()
    val folded = name.lowercase().replace('.', ' ').replace('_', ' ')
    return when (match.kind) {
      "doesNotContain" -> text !in folded
      "startsWith" -> folded.startsWith(text)
      "endsWith" -> folded.endsWith(text)
      "equals" -> folded == text
      "containsAnyWord" -> text.split(' ', ',', ';').filter { it.isNotBlank() }.any { it in folded }
      "wildcard" -> Regex(text.split('*').joinToString(".*") { part -> part.split('?').joinToString(".") { Regex.escape(it) } }).matches(folded)
      else -> text in folded
    }
  }
}
