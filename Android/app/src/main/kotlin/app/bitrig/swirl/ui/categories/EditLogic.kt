package app.bitrig.swirl.ui.categories

import app.bitrig.swirl.engine.Torrent
import app.bitrig.swirl.engine.TransferCategory
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put

// Edit Transfers: what it's set to change, the engine's TransferChange made of it, and what that would do to the transfers as they
// are, without drawing anything, so that it can be tested by itself (EditTransfersTest).

/** What happens to one label of the chosen transfers. */
enum class LabelChoice { Keep, Add, Remove }

/** The engine keeps a label's first hundred characters. */
const val MAXIMUM_LABEL_LENGTH = 100

/** The most kilobytes per second a limit can have, as its row takes them (LimitRow): in bytes, it has to fit into an Int. */
private const val MAXIMUM_KILOBYTES = 1_000_000

/**
 * What Edit Transfers is set to change. What's null or off stays as each transfer has it, as on the iPhone (EditTransfers.swift).
 * @property category Null for no change, "" to take them out of their category, or a category's ID.
 * @property appliesSettings The category's place, limits, seeding goals and priority come along. Off, nothing moves.
 * @property priority The engine's number for it (`TransferPriority.raw`).
 * @property downloadLimit Bytes per second while `changesLimits` is on; null is no limit of their own.
 * @property ratio With `minutes`, the seeding goals while `changesGoals` is on; neither is no goal at all, so they share as long as they run.
 * @property folder A folder on this device, or on the server that's shown, for their files.
 */
data class TransferEdit(
  val category: String? = null,
  val appliesSettings: Boolean = false,
  val labels: Map<String, LabelChoice> = emptyMap(),
  val priority: Int? = null,
  val sequential: Boolean? = null,
  val changesLimits: Boolean = false,
  val downloadLimit: Int? = null,
  val uploadLimit: Int? = null,
  val changesGoals: Boolean = false,
  val ratio: Double? = 2.0,
  val minutes: Int? = null,
  val folder: String? = null,
) {
  val adding: List<String> get() = labels.filterValues { it == LabelChoice.Add }.keys.sortedWith(String.CASE_INSENSITIVE_ORDER)
  val removing: List<String> get() = labels.filterValues { it == LabelChoice.Remove }.keys.sortedWith(String.CASE_INSENSITIVE_ORDER)

  val isEmpty: Boolean
    get() = category == null && adding.isEmpty() && removing.isEmpty() && priority == null && sequential == null && !changesLimits && !changesGoals && folder == null

  /** The same with a label's choice, which No Change takes away. */
  fun withLabel(label: String, choice: LabelChoice): TransferEdit {
    val name = label.trim().take(MAXIMUM_LABEL_LENGTH)
    if (name.isEmpty()) return this
    return copy(labels = if (choice == LabelChoice.Keep) labels - name else labels + (name to choice))
  }

  /** The engine's TransferChange as JSON: Docs/MOBILE.md, `category.change`. A category without its ID takes them out of theirs. */
  fun json(): JsonObject = buildJsonObject {
    category?.let { id ->
      put("category", buildJsonObject {
        if (id.isNotEmpty()) {
          put("id", id)
          put("appliesSettings", appliesSettings)
        }
      })
    }
    put("addLabels", JsonArray(adding.map { JsonPrimitive(it) }))
    put("removeLabels", JsonArray(removing.map { JsonPrimitive(it) }))
    priority?.let { put("priority", it) }
    sequential?.let { put("sequential", it) }
    if (changesLimits) {
      put("limits", buildJsonObject {
        downloadLimit?.let { put("download", limited(it)) }
        uploadLimit?.let { put("upload", limited(it)) }
      })
    }
    if (changesGoals) {
      put("seeding", buildJsonObject {
        ratio?.let { put("ratio", it.coerceIn(0.1, 1_000.0)) }
        minutes?.let { put("minutes", it.coerceIn(60, 365 * 24 * 60)) }
      })
    }
    folder?.let { put("folder", it) }
  }
}

/** Bytes per second within what the engine takes: at least a kilobyte. */
private fun limited(bytes: Int) = bytes.coerceIn(1024, MAXIMUM_KILOBYTES * 1024)

/** A part of the change, for the lines of What Changes. */
enum class EditPart { Category, Place, Add, Remove, Priority, Sequential, Limits, Goals, Folder }

/** One line of What Changes: a part of the change, and for how many of the chosen transfers it's a change. */
data class EditLine(val part: EditPart, val changes: Int)

/** What each part of the change would do to the chosen transfers as they are now. Transfers in the cloud keep their place. */
fun TransferEdit.preview(chosen: List<Torrent>, categories: List<TransferCategory>): List<EditLine> {
  val lines = mutableListOf<EditLine>()
  when (val id = category) {
    null -> Unit
    "" -> lines += EditLine(EditPart.Category, chosen.count { it.category != null })
    else -> {
      // With its settings, every one of them takes them again.
      lines += EditLine(EditPart.Category, if (appliesSettings) chosen.size else chosen.count { it.category != id })
      val target = categories.firstOrNull { it.id == id }?.takeIf { appliesSettings && folder == null && it.movingFolder() != null }
      if (target != null) {
        lines += EditLine(EditPart.Place, chosen.count { torrent -> torrent.destination == null && target.folderFor(torrent)?.let { !isSameFolder(it, torrent.savePath) } == true })
      }
    }
  }
  val added = adding
  if (added.isNotEmpty()) lines += EditLine(EditPart.Add, chosen.count { torrent -> added.any { it !in torrent.labels } })
  val removed = removing
  if (removed.isNotEmpty()) lines += EditLine(EditPart.Remove, chosen.count { torrent -> removed.any { it in torrent.labels } })
  priority?.let { wanted -> lines += EditLine(EditPart.Priority, chosen.count { it.priority != wanted }) }
  sequential?.let { wanted -> lines += EditLine(EditPart.Sequential, chosen.count { it.isSequential != wanted }) }
  if (changesLimits) {
    val down = downloadLimit?.let(::limited)
    val up = uploadLimit?.let(::limited)
    lines += EditLine(EditPart.Limits, chosen.count { it.downloadLimit != down || it.uploadLimit != up })
  }
  if (changesGoals) lines += EditLine(EditPart.Goals, chosen.count { it.ratioLimit != ratio || it.seedTimeLimitMinutes != minutes })
  folder?.let { path -> lines += EditLine(EditPart.Folder, chosen.count { it.destination == null && !isSameFolder(path, it.savePath) }) }
  return lines
}

/** The folder a category moves files to when its settings come along: its own place, or its folder for unfinished files. */
fun TransferCategory.movingFolder(): String? = place?.folder?.takeIf { it.isNotEmpty() } ?: unfinishedFolder?.takeIf { it.isNotEmpty() }

/** Where a transfer's files go with a category's settings: unfinished ones wait in its folder for them, if it has one. */
fun TransferCategory.folderFor(torrent: Torrent): String? {
  val finished = place?.folder?.takeIf { it.isNotEmpty() }
  return if (torrent.isComplete) finished else unfinishedFolder?.takeIf { it.isNotEmpty() } ?: finished
}

/** Whether two paths name the same folder, with or without a slash at the end. */
fun isSameFolder(a: String, b: String) = a.trimEnd('/').ifEmpty { "/" } == b.trimEnd('/').ifEmpty { "/" }

/** A folder's last part, as the rows show it. */
fun folderName(path: String) = path.trimEnd('/').substringAfterLast('/').ifEmpty { path }
