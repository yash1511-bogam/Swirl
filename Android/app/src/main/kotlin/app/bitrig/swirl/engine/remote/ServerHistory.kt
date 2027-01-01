package app.bitrig.swirl.engine.remote

import app.bitrig.swirl.engine.HistoryEntry
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.longOrNull

/**
 * A server's history as a file on this phone, for sharing. A server doesn't hand out files of its own cache (`history.export`), so this
 * phone makes the same file that the engine's TransferHistory.export makes, from what the server's `history.get` answers, with the names the
 * server gives its categories.
 */
object ServerHistory {
  /** Rows taken from a server at most: years of days, each with its categories and trackers. */
  const val MOST_ENTRIES = 200_000

  /** The rows of `history.get`'s answer, each one checked. One that can't be read is left out. */
  fun entries(answer: JsonElement?): List<HistoryEntry>? {
    val list = (answer as? JsonObject)?.get("entries") as? JsonArray ?: return null
    return list.asSequence().mapNotNull { it as? JsonObject }.take(MOST_ENTRIES).mapNotNull(::entry).toList()
  }

  private fun entry(row: JsonObject): HistoryEntry? {
    fun text(key: String, limit: Int) = (row[key] as? JsonPrimitive)?.takeIf { it.isString }?.content?.let { Text.clean(it, limit) }
    fun count(key: String) = (row[key] as? JsonPrimitive)?.takeIf { !it.isString }?.longOrNull?.takeIf { it >= 0 } ?: 0L
    val day = text("day", 10)?.takeIf { DAY.matches(it) } ?: return null
    return HistoryEntry(day, text("category", 100).orEmpty(), text("tracker", 255).orEmpty(), count("downloaded"), count("uploaded"), count("finished").coerceAtMost(Int.MAX_VALUE.toLong()).toInt())
  }

  /** The names of the server's categories by their IDs, from its `categories` state. */
  fun categoryNames(state: JsonElement?): Map<String, String> {
    val list = ((state as? JsonObject)?.get("settings") as? JsonObject)?.get("categories") as? JsonArray ?: return emptyMap()
    return list.asSequence().mapNotNull { it as? JsonObject }.take(1_000).mapNotNull { category ->
      val id = (category["id"] as? JsonPrimitive)?.takeIf { it.isString }?.content ?: return@mapNotNull null
      val name = (category["name"] as? JsonPrimitive)?.takeIf { it.isString }?.content?.let { Text.clean(it, 200) } ?: return@mapNotNull null
      id to name
    }.toMap()
  }

  /** "csv" or "json", as `history.export` takes them. */
  fun file(entries: List<HistoryEntry>, format: String, names: Map<String, String>): String = if (format == "json") json(entries, names) else csv(entries, names)

  fun csv(entries: List<HistoryEntry>, names: Map<String, String>): String {
    val lines = ArrayList<String>(entries.size + 1)
    lines += "Day,Category,Tracker,Downloaded,Uploaded,Finished"
    for (entry in entries) {
      val category = if (entry.category.isEmpty()) "" else names[entry.category] ?: entry.category
      lines += listOf(cell(entry.day), cell(category), cell(entry.tracker), "${entry.downloaded}", "${entry.uploaded}", "${entry.finished}").joinToString(",")
    }
    return lines.joinToString("\r\n") + "\r\n"
  }

  /** Indented, with the names in order, as the engine's JSONEncoder writes it. */
  fun json(entries: List<HistoryEntry>, names: Map<String, String>): String {
    if (entries.isEmpty()) return "[\n\n]"
    return entries.joinToString(",\n", "[\n", "\n]") { entry ->
      val name = if (entry.category.isEmpty()) "" else names[entry.category].orEmpty()
      listOf(
        "category" to quoted(entry.category), "categoryName" to quoted(name), "day" to quoted(entry.day), "downloaded" to "${entry.downloaded}",
        "finished" to "${entry.finished}", "tracker" to quoted(entry.tracker), "uploaded" to "${entry.uploaded}",
      ).joinToString(",\n", "  {\n", "\n  }") { (key, value) -> "    \"$key\" : $value" }
    }
  }

  /**
   * One cell of a CSV file. Names come from torrent files and can be made to look like a formula, which a spreadsheet would run, so such a
   * cell starts with an apostrophe instead.
   */
  fun cell(text: String): String {
    val value = if (text.isNotEmpty() && text[0] in "=+-@\t\r") "'$text" else text
    if (value.none { it == ',' || it == '"' || it == '\n' || it == '\r' }) return value
    return "\"" + value.replace("\"", "\"\"") + "\""
  }

  private fun quoted(text: String) = JsonPrimitive(text).toString()

  private val DAY = Regex("\\d{4}-\\d{2}-\\d{2}")
}
