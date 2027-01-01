package app.bitrig.swirl.engine.remote

import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.longOrNull

/**
 * JSON Merge Patch (RFC 7396), as RemoteKit's MergePatch.swift: how a state changes from one value to the next. Members in the patch
 * replace those of the state, objects are patched member by member, and a null removes a member.
 */
object MergePatch {
  fun apply(patch: JsonElement, target: JsonElement): JsonElement {
    if (patch !is JsonObject) return patch
    val members = LinkedHashMap<String, JsonElement>((target as? JsonObject).orEmpty())
    for ((name, change) in patch) {
      if (change is JsonNull) members.remove(name) else members[name] = apply(change, members[name] ?: JsonNull)
    }
    return JsonObject(members)
  }

  /** The patch that turns `old` into `new`, or null when nothing changed. Only for tests here: the server makes them. */
  fun diff(old: JsonElement, new: JsonElement): JsonElement? {
    if (old == new) return null
    if (old !is JsonObject || new !is JsonObject) return new
    val patch = LinkedHashMap<String, JsonElement>()
    for (name in old.keys) if (name !in new) patch[name] = JsonNull
    for ((name, value) in new) {
      val previous = old[name]
      if (previous == null) patch[name] = value else diff(previous, value)?.let { patch[name] = it }
    }
    return if (patch.isEmpty()) null else JsonObject(patch)
  }
}

/**
 * How a topic's state is written while it travels. Lists of things with an id become objects by that id, so that a patch only
 * carries what changed: `[{id: a, …}, {id: b, …}]` travels as `{"@items": {a: {…}, b: {…}}, "@order": [a, b]}`. A list in which
 * not every item has an id of its own stays a list.
 */
class TopicShape(val keyed: List<Keyed> = emptyList()) {
  /** @property path The names on the way to the list; "*" stands for every member of an object. */
  data class Keyed(val path: List<String>, val key: String)

  /** The form that travels. */
  fun flatten(value: JsonElement): JsonElement = keyed.fold(value) { result, keyed -> transform(result, keyed.path, 0, true, keyed.key) }

  /** The form the bridge's events have, which the app reads. */
  fun unflatten(value: JsonElement): JsonElement = keyed.asReversed().fold(value) { result, keyed -> transform(result, keyed.path, 0, false, keyed.key) }

  private fun transform(value: JsonElement, path: List<String>, at: Int, toKeyed: Boolean, key: String): JsonElement {
    if (at == path.size) return if (toKeyed) keyedForm(value, key) else listForm(value)
    if (value !is JsonObject) return value
    val members = LinkedHashMap<String, JsonElement>(value)
    val first = path[at]
    if (first == "*") {
      for ((name, member) in value) members[name] = transform(member, path, at + 1, toKeyed, key)
    } else {
      val member = value[first] ?: return value
      members[first] = transform(member, path, at + 1, toKeyed, key)
    }
    return JsonObject(members)
  }

  private fun keyedForm(value: JsonElement, key: String): JsonElement {
    if (value !is JsonArray) return value
    val byId = LinkedHashMap<String, JsonElement>()
    val order = ArrayList<JsonElement>(value.size)
    for (item in value) {
      val id = id(item, key) ?: return value
      if (byId.put(id, item) != null) return value
      order += JsonPrimitive(id)
    }
    return JsonObject(mapOf(ITEMS to JsonObject(byId), ORDER to JsonArray(order)))
  }

  private fun listForm(value: JsonElement): JsonElement {
    if (value !is JsonObject || value.size != 2) return value
    val byId = value[ITEMS] as? JsonObject ?: return value
    val ids = value[ORDER] as? JsonArray ?: return value
    return JsonArray(ids.mapNotNull { id -> (id as? JsonPrimitive)?.takeIf { it.isString }?.content?.let { byId[it] } })
  }

  private fun id(item: JsonElement, key: String): String? {
    val value = (item as? JsonObject)?.get(key) as? JsonPrimitive ?: return null
    if (value is JsonNull) return null
    return if (value.isString) value.contentOrNull else value.longOrNull?.toString()
  }

  private companion object {
    const val ITEMS = "@items"
    const val ORDER = "@order"
  }
}

/** The states and events that a device can watch: the Android bridge's events, with the same names and contents (RemoteKit's MergePatch.swift). */
object RemoteTopics {
  /** Topics whose latest value is all that counts: they come whole, and then only what changed. */
  val states: Map<String, TopicShape> = mapOf(
    "update" to TopicShape(listOf(TopicShape.Keyed(listOf("torrents"), "id"), TopicShape.Keyed(listOf("labels"), "name"), TopicShape.Keyed(listOf("trackers"), "host"))),
    "media" to TopicShape(listOf(TopicShape.Keyed(listOf("items"), "id"))),
    "uploads" to TopicShape(listOf(TopicShape.Keyed(listOf("items"), "id"))),
    "feeds" to TopicShape(listOf(TopicShape.Keyed(listOf("feeds"), "id"), TopicShape.Keyed(listOf("items", "*"), "id"))),
    "feedRules" to TopicShape(listOf(TopicShape.Keyed(listOf("rules"), "id"), TopicShape.Keyed(listOf("history"), "id"), TopicShape.Keyed(listOf("waiting"), "id"))),
    "cloud" to TopicShape(listOf(TopicShape.Keyed(listOf("accounts"), "id"))),
    "settings" to TopicShape(),
    // Categories with their rules, how many transfers each has, and changes of many transfers at once.
    "categories" to TopicShape(listOf(TopicShape.Keyed(listOf("settings", "categories"), "id"), TopicShape.Keyed(listOf("settings", "rules"), "id"), TopicShape.Keyed(listOf("batches"), "id"))),
    // Uploads that services keep unfinished, by connection, and folders kept in step with the cloud.
    "unfinished" to TopicShape(listOf(TopicShape.Keyed(listOf("accounts", "*", "uploads"), "id"))),
    "sync" to TopicShape(listOf(TopicShape.Keyed(listOf("pairs"), "id"))),
    // Web downloads, in the queue's order.
    "web" to TopicShape(listOf(TopicShape.Keyed(listOf("downloads"), "id"))),
    // The server's own pages: the route with the Test, its backups with what's under way, and what each watched folder did. They're
    // small, so their lists travel whole, and ServerPages.kt reads them before the pages show them.
    "route" to TopicShape(),
    "backups" to TopicShape(),
    "watchedFolders" to TopicShape(),
  )

  /**
   * Topics that happen once. A device that isn't connected then doesn't get them later. `uploadsFinished` says that nothing is left to send
   * to the cloud there, which this phone tells as it does for its own uploads.
   */
  val events = setOf("completed", "failed", "metadata", "mediaCompleted", "mediaFailed", "webCompleted", "webFailed", "uploadsFinished", "problem", "creating")

  val all get() = (states.keys + events).sorted()
}
