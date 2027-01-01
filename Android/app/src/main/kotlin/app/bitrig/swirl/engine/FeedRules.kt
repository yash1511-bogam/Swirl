package app.bitrig.swirl.engine

import kotlinx.serialization.Serializable

/**
 * A rule that downloads the new items of feeds it fits, as the engine keeps it (`FeedRule` in Swift). Rules are tried in their
 * order, and the first whose conditions fit an item decides. Docs/MOBILE.md describes the shapes.
 */
@Serializable
data class FeedRule(
  /** Empty for a new one, which gets its ID when it's saved. */
  val id: String = "",
  val name: String = "",
  val isEnabled: Boolean = true,
  /** The feeds it reads, by ID. Empty reads every feed. */
  val feeds: List<String> = emptyList(),
  /** All of them have to fit. */
  val conditions: List<FeedCondition> = emptyList(),
  /** Set when it follows a series, so that each episode comes once. */
  val series: SeriesOptions? = null,
  val action: FeedAction = FeedAction(),
  /** The feed whose word filter of an earlier version it was made from. */
  val origin: String? = null,
  val created: Double? = null,
  /** Only in what the engine sends: when it last fitted something, how much it downloaded, and what went wrong. */
  val lastMatched: Double? = null,
  val downloads: Int = 0,
  val problem: String? = null,
)

/**
 * One thing a rule asks about an item. Words are separated by spaces or commas; "quotes" keep a phrase together.
 * @property atLeast Bytes for [SIZE], seeds for [SEEDS].
 * @property atMost Bytes for [SIZE], seconds for [AGE].
 */
@Serializable
data class FeedCondition(val type: String, val text: String? = null, val atLeast: Long? = null, val atMost: Long? = null) {
  companion object {
    const val CONTAINS_ALL = "containsAll"
    const val CONTAINS_ANY = "containsAny"
    const val CONTAINS_NONE = "containsNone"
    const val MATCHES = "matches"
    const val DOES_NOT_MATCH = "doesNotMatch"
    const val CATEGORY = "category"
    const val SIZE = "size"
    const val AGE = "age"
    const val SEEDS = "seeds"
  }
}

/** How a rule follows a series. */
@Serializable
data class SeriesOptions(
  /** The series' name. Empty follows whichever series the conditions let through. */
  val title: String = "",
  /** The first episode it takes. */
  val start: SeriesStart? = null,
  val quality: QualityPreference? = null,
  /** Seconds it waits for the preferred quality after the first release of an episode. */
  val wait: Double = 0.0,
  /** Takes a PROPER or REPACK of an episode it has. */
  val takesCorrections: Boolean = true,
  val takesSeasonPacks: Boolean = false,
)

/** {season,episode}, or {date:"2024-03-01"} for shows that go by the day. */
@Serializable
data class SeriesStart(val season: Int? = null, val episode: Int? = null, val date: String? = null)

/** @property source "remux", "bluray", "web", "webrip", "tv", "dvd", "screener" or "cam". @property codec "av1", "hevc", "avc" or "xvid". */
@Serializable
data class QualityPreference(
  val resolution: Int? = null,
  val source: String? = null,
  val codec: String? = null,
  /** Never takes a copy filmed in a cinema or meant for critics. */
  val avoidsPoorCopies: Boolean = true,
)

/** What happens with what a rule downloads. */
@Serializable
data class FeedAction(
  /** A category by its ID. Null leaves it to the categories' own rules. */
  val category: String? = null,
  /** Null is the category's place, or the usual one. */
  val place: FeedPlace? = null,
  val startsPaused: Boolean = false,
  /** 1, 2, 4 or 8; null is the category's, or normal. */
  val priority: Int? = null,
  /** Bytes per second for this transfer. */
  val downloadLimit: Long? = null,
  val uploadLimit: Long? = null,
  val labels: List<String> = emptyList(),
)

/** A folder on this device, or one in a cloud connection, as `Save` is written. */
@Serializable
data class FeedPlace(val folder: String? = null, val cloud: CloudLocation? = null)

@Serializable
data class FeedRuleState(
  val rules: List<FeedRule> = emptyList(),
  /** The newest hundred: `FeedRuleStore.history` asks for all of them. */
  val history: List<FeedHistoryEntry> = emptyList(),
  /** Episodes that wait for a better quality, the one that's due first first. */
  val waiting: List<FeedWaiting> = emptyList(),
)

/** One thing that was downloaded from a feed, by a rule or, without [rule], by the person. */
@Serializable
data class FeedHistoryEntry(
  val id: String,
  val date: Double = 0.0,
  val rule: String? = null,
  val ruleName: String = "",
  val feed: String = "",
  val feedTitle: String = "",
  val title: String = "",
  val episode: String? = null,
  /** "added", "alreadyThere" or "failed". */
  val outcome: String = "added",
  val message: String? = null,
  val torrent: String? = null,
)

@Serializable
data class FeedWaiting(val id: String, val rule: String = "", val show: String = "", val episode: String = "", val until: Double = 0.0, val best: String = "")

/** Why an item does or doesn't fit, in the person's language. */
@Serializable
data class FeedReason(val kind: String = "", val fits: Boolean = false, val text: String = "")

/** What a rule would do with one item. [decision] is "download", "wait", "skip", "noMatch", "downloaded" or "otherRule". */
@Serializable
data class FeedPreviewEntry(
  val id: String,
  val feedID: String = "",
  val itemID: String = "",
  val title: String = "",
  val feedTitle: String = "",
  val published: Double? = null,
  val decision: String = "noMatch",
  val reasons: List<FeedReason> = emptyList(),
  val episode: String? = null,
  val quality: String? = null,
  val waitsUntil: Double? = null,
  val otherRule: String? = null,
)

@Serializable
data class FeedPreview(val entries: List<FeedPreviewEntry> = emptyList())

@Serializable
data class FeedHistory(val entries: List<FeedHistoryEntry> = emptyList())

/** What was moved in from a file: feeds and rules that were added, and what was there already or couldn't be used. */
@Serializable
data class FeedImportResult(val feeds: Int = 0, val rules: Int = 0, val skipped: Int = 0)
