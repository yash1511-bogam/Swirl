package app.bitrig.swirl.ui.categories

import app.bitrig.swirl.engine.BatchStatus
import app.bitrig.swirl.engine.CategoryCondition
import app.bitrig.swirl.engine.CategoryPlace
import app.bitrig.swirl.engine.CategoryRule
import app.bitrig.swirl.engine.CategorySettings
import app.bitrig.swirl.engine.CategorySuggestion
import app.bitrig.swirl.engine.CloudLocation
import app.bitrig.swirl.engine.TextMatch
import app.bitrig.swirl.store.SaveLocation
import java.math.BigDecimal
import java.math.RoundingMode
import java.net.URI
import java.net.URLDecoder
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.update
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.booleanOrNull
import kotlinx.serialization.json.contentOrNull

// What the category screens decide without drawing anything, so that it can be tested by itself (CategoriesTest).

/** The colours a category can have, in the order they're offered. "plain" is the accent. */
val categoryColours = listOf("plain", "red", "orange", "yellow", "green", "mint", "teal", "blue", "indigo", "purple", "pink", "brown", "grey")

/** The kinds of file a rule can ask about, as the engine names them. */
val fileKinds = listOf("video", "audio", "image", "book", "document", "archive", "diskImage", "software", "other")

/** What a rule's conditions can ask about, in the order they're offered. */
val conditionTypes = listOf("name", "tracker", "size", "kind", "private", "feed", "watchedFolder")

val textMatches = listOf("contains", "doesNotContain", "startsWith", "endsWith", "equals", "wildcard", "containsAnyWord")

/** The parts a naming pattern can have, each written in braces. */
val namingParts = listOf("name", "category", "tracker", "date", "year", "month", "day", "time", "added")

/** What happens to a transfer once its seeding goal is reached. */
val goalActions = listOf("stop", "remove", "removeWithFiles")

/** A torrent can name many trackers. Rules only need to know the first few hundred hosts. */
const val MAXIMUM_TRACKERS = 200

/** What the engine keeps of endings and words, at most. */
const val MAXIMUM_ENTRIES = 100

/** The host of every tracker in a torrent file's tiers, the way the rules compare them. */
fun trackerHosts(tiers: JsonElement?): List<String> {
  val urls = (tiers as? JsonArray).orEmpty().flatMap { tier ->
    if (tier is JsonArray) tier.mapNotNull { (it as? JsonPrimitive)?.contentOrNull } else listOfNotNull((tier as? JsonPrimitive)?.contentOrNull)
  }
  return urls.take(MAXIMUM_TRACKERS).mapNotNull(::host).distinct()
}

/** The same for the `tr` parameters of a magnet link. */
fun magnetTrackerHosts(link: String): List<String> = Regex("[?&]tr=([^&]+)").findAll(link).take(MAXIMUM_TRACKERS)
  .mapNotNull { runCatching { URLDecoder.decode(it.groupValues[1], "UTF-8") }.getOrNull() }.mapNotNull(::host).distinct().toList()

/** A tracker's host from its address, in small letters, or null for something that isn't an address. */
fun host(address: String): String? = runCatching { URI(address.trim()).host }.getOrNull()?.lowercase()?.trimEnd('.')?.takeIf { it.isNotEmpty() }

/** What a person typed for a tracker: an address or a host, kept as the host. */
fun trackerValue(typed: String): String = host(typed) ?: typed.trim().lowercase().trimEnd('/')

/** "nfo, .exe txt" as the engine keeps endings: without their dot, in small letters, each once. */
fun endings(text: String): List<String> =
  text.split(',', ' ', ';').map { it.trim().trimStart('.').lowercase() }.filter { it.isNotEmpty() }.distinct().take(MAXIMUM_ENTRIES)

/** Words, one between each two commas. */
fun words(text: String): List<String> = text.split(',', ';').map { it.trim() }.filter { it.isNotEmpty() }.distinct().take(MAXIMUM_ENTRIES)

/** Sizes are typed in megabytes or gigabytes, as the system counts them. */
enum class SizeUnit(val bytes: Long) { MB(1_000_000), GB(1_000_000_000) }

/** A size typed in a unit, in bytes, or null when there's no number in it. Both "1,5" and "1.5" are a number and a half. */
fun bytes(typed: String, unit: SizeUnit): Long? {
  val number = typed.trim().replace(',', '.').toBigDecimalOrNull() ?: return null
  if (number.signum() < 0 || number > BigDecimal(100_000_000)) return null
  return number.multiply(BigDecimal(unit.bytes)).setScale(0, RoundingMode.HALF_UP).toLong()
}

/** A size as it's typed in a unit, without zeros at the end. */
fun amount(bytes: Long?, unit: SizeUnit): String =
  bytes?.let { BigDecimal(it).divide(BigDecimal(unit.bytes), 3, RoundingMode.HALF_UP).stripTrailingZeros().toPlainString() }.orEmpty()

/** The unit that shows a size without a long row of digits. */
fun unitFor(bytes: Long?): SizeUnit = if (bytes != null && bytes > 0 && bytes % SizeUnit.GB.bytes != 0L && bytes < 10 * SizeUnit.GB.bytes) SizeUnit.MB else SizeUnit.GB

/** A new condition of a kind, with what it needs to mean something. */
fun newCondition(type: String): CategoryCondition = when (type) {
  "name" -> CategoryCondition(type, match = TextMatch("contains", ""))
  "size" -> CategoryCondition(type, atLeast = SizeUnit.GB.bytes)
  "kind" -> CategoryCondition(type, JsonPrimitive("video"))
  "private" -> CategoryCondition(type, JsonPrimitive(true))
  else -> CategoryCondition(type, JsonPrimitive(""))
}

/** Whether a condition says enough to be kept. An empty one would fit everything or nothing. */
fun CategoryCondition.isComplete(): Boolean = when (type) {
  "name" -> !match?.text.isNullOrBlank()
  "size" -> (atLeast != null || atMost != null) && (atLeast == null || atMost == null || atLeast <= atMost)
  "private" -> (value as? JsonPrimitive)?.booleanOrNull != null
  else -> !text.isNullOrBlank()
}

/** Whether a rule can be saved: a category there is, and at least one condition, each of which says something. */
fun CategoryRule.isComplete(categories: Collection<String>) = category in categories && conditions.isNotEmpty() && conditions.all { it.isComplete() }

/** The settings with a rule that isn't saved yet in its place, or at the end if it's new, for the preview. */
fun CategorySettings.trying(rule: CategoryRule): CategorySettings =
  copy(rules = if (rules.any { it.id == rule.id }) rules.map { if (it.id == rule.id) rule else it } else rules + rule)

/** Where a category puts its transfers, as the add sheet and the place rows know places. */
fun CategoryPlace.location(): SaveLocation? = folder?.takeIf { it.isNotEmpty() }?.let { SaveLocation.Folder(it) } ?: cloudLocation?.let { SaveLocation.Cloud(it) }

fun SaveLocation.categoryPlace(): CategoryPlace = when (this) {
  is SaveLocation.Folder -> CategoryPlace(folder = path)
  is SaveLocation.Cloud -> CategoryPlace(cloud = location.text)
}

/** Where the rules' category would put something that's being added: {folder} or {cloud:{account,path}}. */
fun CategorySuggestion.place(): SaveLocation? {
  val save = save as? JsonObject ?: return null
  (save["folder"] as? JsonPrimitive)?.contentOrNull?.takeIf { it.isNotEmpty() }?.let { return SaveLocation.Folder(it) }
  val cloud = save["cloud"] as? JsonObject ?: return null
  val account = (cloud["account"] as? JsonPrimitive)?.contentOrNull?.takeIf { it.isNotEmpty() } ?: return null
  return SaveLocation.Cloud(CloudLocation(account, (cloud["path"] as? JsonPrimitive)?.contentOrNull.orEmpty()))
}

/**
 * The files that the add sheet leaves out by itself for the category the rules choose. What the person changed stays as they changed it.
 * @param skipped What's left out now. @param auto What was left out by itself before. @param wanted What the category leaves out now.
 * @return What's left out from now on, and what of that was by itself.
 */
fun autoSkipped(skipped: Set<Int>, auto: Set<Int>, wanted: Set<Int>): Pair<Set<Int>, Set<Int>> {
  val stillAuto = auto.intersect(skipped)
  // Files the person took back in stay in.
  val takenBack = auto - skipped
  val added = wanted - skipped - takenBack
  return (skipped - (stillAuto - wanted) + added) to (stillAuto.intersect(wanted) + added)
}

// Changes to many transfers

/** The batch that a change began, among the engine's: the newest that wasn't there before, and doesn't undo another. */
fun newBatch(batches: List<BatchStatus>, before: Set<String>): BatchStatus? = batches.lastOrNull { it.id !in before && it.undoes == null }

/** What undoes a batch, once the engine began it. */
fun undoOf(batches: List<BatchStatus>, id: String): BatchStatus? = batches.lastOrNull { it.undoes == id }

/** What a finished batch did, in numbers: how many changed, and how many couldn't. */
fun BatchStatus.outcome(): Pair<Int, Int> = (done - failures.size).coerceAtLeast(0) to failures.size

/**
 * A change to many transfers that the person began, for the notice that follows it until it's done.
 * @property before The batches there were, so that the new one can be told apart. Its ID comes with the event, which can be first.
 */
data class StartedBatch(val title: String, val before: Set<String>, val serial: Long, val batch: String? = null, val isUndoing: Boolean = false)

/** The one change that a notice follows. Starting another one takes its place. */
object BatchNotices {
  private val current = MutableStateFlow<StartedBatch?>(null)
  val started: StateFlow<StartedBatch?> = current
  private var serial = 0L

  @Synchronized
  fun begin(title: String, batches: List<BatchStatus>) {
    serial += 1
    current.value = StartedBatch(title, batches.map { it.id }.toSet(), serial)
  }

  fun found(serial: Long, batch: String) = change(serial) { it.copy(batch = batch) }
  fun undoing(serial: Long) = change(serial) { it.copy(isUndoing = true) }
  fun end(serial: Long) = change(serial) { null }

  private fun change(serial: Long, edit: (StartedBatch) -> StartedBatch?) = current.update { if (it?.serial == serial) edit(it) else it }
}
