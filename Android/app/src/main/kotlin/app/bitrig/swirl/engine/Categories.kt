package app.bitrig.swirl.engine

import kotlinx.serialization.Serializable
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.contentOrNull

/**
 * Categories, their rules and the files every transfer leaves out, as App/Model/AppSettings.swift keeps them. The engine
 * sorts what's added with them, and does what they say once a transfer is finished. The names are the engine's.
 */
@Serializable
data class CategorySettings(
  val version: Int = 1,
  /** In the order people see them. */
  val categories: List<TransferCategory> = emptyList(),
  /** Tried from the first to the last; the first that fits chooses. */
  val rules: List<CategoryRule> = emptyList(),
  /** The category for what no rule chooses. */
  val fallback: String? = null,
  val skip: FileSkipRules = FileSkipRules(),
) {
  fun category(id: String?) = categories.firstOrNull { it.id == id }
}

@Serializable
data class TransferCategory(
  val id: String,
  val name: String = "",
  /** "plain", "red", "orange", "yellow", "green", "mint", "teal", "blue", "indigo", "purple", "pink", "brown" or "grey". */
  val colour: String = "plain",
  /** Where finished files go; null keeps the usual place. */
  val place: CategoryPlace? = null,
  /** A folder on this device for files that aren't finished yet. */
  val unfinishedFolder: String? = null,
  /** Bytes per second. */
  val downloadLimit: Int? = null,
  val uploadLimit: Int? = null,
  /** Null uses the general seeding goals. */
  val seeding: SeedingGoals? = null,
  /** "stop", "remove" or "removeWithFiles". */
  val whenGoalReached: String = "stop",
  /** `TransferPriority.raw`; null is normal. */
  val priority: Int? = null,
  val startsPaused: Boolean? = null,
  val sequential: Boolean? = null,
  val queue: CategoryQueueRules = CategoryQueueRules(),
  /** Null uses the general ones. */
  val skip: FileSkipRules? = null,
  /** Such as "{category}/{name} ({year})". The parts are name, category, tracker, date, year, month, day, time and added. */
  val naming: String? = null,
  val afterwards: AfterwardsActions = AfterwardsActions(),
)

/** A folder on this device, or "account/path" in the cloud. */
@Serializable
data class CategoryPlace(val folder: String? = null, val cloud: String? = null) {
  val cloudLocation get() = cloud?.let(CloudLocation::parse)
}

/** A goal with neither number means sharing for as long as the transfer runs. */
@Serializable
data class SeedingGoals(val ratio: Double? = null, val minutes: Int? = null)

/** What the queue does with a category's transfers; null is the general setting. */
@Serializable
data class CategoryQueueRules(val maxActiveDownloads: Int? = null, val maxActiveSeeds: Int? = null)

/** What happens once a transfer is finished, in this order. */
@Serializable
data class AfterwardsActions(
  val unpack: UnpackPlace? = null,
  /** "account/path". */
  val copyToCloud: String? = null,
  val notifies: Boolean = false,
  /** Sent along with the broadcast, which Tasker and other apps receive; the name of a Shortcut on Apple's devices. */
  val automation: String? = null,
)

/** Beside the archive, or in a folder of its own. */
@Serializable
data class UnpackPlace(val beside: Boolean? = null, val folder: String? = null)

@Serializable
data class FileSkipRules(val skipsSamples: Boolean = false, val endings: List<String> = emptyList(), val words: List<String> = emptyList())

@Serializable
data class CategoryRule(
  val id: String,
  val name: String = "",
  val isEnabled: Boolean = true,
  val category: String = "",
  val conditions: List<CategoryCondition> = emptyList(),
  /** Whether all conditions have to fit, or one is enough. */
  val needsAll: Boolean = true,
)

/**
 * One thing a rule asks: `type` is "tracker" (value: address), "name" (match), "size" (atLeast, atMost in bytes), "kind" (value: video,
 * audio, image, book, document, archive, diskImage, software or other), "feed" or "watchedFolder" (value: ID) or "private" (value: true or false).
 */
@Serializable
data class CategoryCondition(
  val type: String,
  val value: JsonElement? = null,
  val match: TextMatch? = null,
  val atLeast: Long? = null,
  val atMost: Long? = null,
) {
  val text get() = (value as? JsonPrimitive)?.contentOrNull
}

/** `kind` is "contains", "doesNotContain", "startsWith", "endsWith", "equals", "wildcard" or "containsAnyWord". */
@Serializable
data class TextMatch(val kind: String = "contains", val text: String = "")

/** How far a change to many transfers got. */
@Serializable
data class BatchStatus(
  val id: String,
  val total: Int = 0,
  val done: Int = 0,
  /** Why some didn't change, by transfer. */
  val failures: Map<String, String> = emptyMap(),
  val isFinished: Boolean = false,
  val wasCancelled: Boolean = false,
  val canUndo: Boolean = false,
  val undoes: String? = null,
  val movesFiles: Boolean = false,
) {
  val fraction get() = if (total == 0) 1.0 else done.toDouble() / total
}

/** The `categories` event. */
@Serializable
data class CategoriesState(
  val settings: CategorySettings = CategorySettings(),
  /** Transfers in each category, by its ID. */
  val counts: Map<String, Int> = emptyMap(),
  val batches: List<BatchStatus> = emptyList(),
  /** Copies to the cloud that are under way. */
  val waiting: List<AfterwardsNotice> = emptyList(),
)

/** What happens after a transfer finished, while that's under way or if something went wrong; part of `Torrent`. */
@Serializable
data class AfterwardsStatus(
  /** "rename", "move", "unpack", "copyToCloud", "notify" or "automation"; null once all is done. */
  val step: String? = null,
  val done: Int = 0,
  val total: Int = 0,
  /** Of unpacking. */
  val progress: Double? = null,
  /** It waits for something else, such as an upload. */
  val isWaiting: Boolean = false,
  val problems: List<String> = emptyList(),
  val results: List<String> = emptyList(),
)

/** The `category.notify` and `category.automation` events, and what waits in `CategoriesState`. */
@Serializable
data class AfterwardsNotice(
  val id: String,
  val name: String = "",
  val category: String? = null,
  val step: Int = 0,
  /** "copyToCloud", "notify" or "automation". */
  val action: String = "",
  val automation: String? = null,
  /** Where the files are on this device. */
  val path: String? = null,
  val results: List<String> = emptyList(),
  val problems: List<String> = emptyList(),
  /** For a notification, in the person's language. */
  val title: String? = null,
  val body: String? = null,
)

/** What the rules would do with a transfer that's there already. */
@Serializable
data class CategoryPreview(
  val id: String,
  val name: String = "",
  val current: String? = null,
  val proposed: String? = null,
  val rule: String? = null,
  val isByTriedRule: Boolean = false,
  val isUndecided: Boolean = false,
  val changes: Boolean = false,
)

/** What the rules say about something that's being added: "category", "none" or "undecided" until a link's files are known. */
@Serializable
data class CategorySuggestion(
  val decision: String = "none",
  val category: String? = null,
  /** Where the category puts it: {folder} or {cloud:{account,path}}. */
  val save: JsonElement? = null,
  /** Files it leaves out, by index. */
  val skipped: List<Int> = emptyList(),
)

/** The answer of the methods that change many transfers at once. */
@Serializable
data class BatchStarted(val batch: String = "")
