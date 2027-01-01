package app.bitrig.swirl.engine

import kotlinx.serialization.Serializable

/**
 * How the queue decides what runs and when: slow transfers, the order of seeds, time plans and conditions. The same JSON as
 * `QueueRules` in the engine, which keeps it as the setting "queue". Docs/MOBILE.md describes it.
 */
@Serializable
data class QueueRules(
  val version: Int = 1,
  val slow: SlowTransfers = SlowTransfers(),
  val seedingOrder: SeedingOrder = SeedingOrder.queue,
  val plans: List<TimePlan> = emptyList(),
  val conditions: RunConditions = RunConditions(),
)

/** Transfers slower than these, in bytes per second, for `patience` seconds, don't take a place in the queue. */
@Serializable
data class SlowTransfers(val isEnabled: Boolean = false, val downloadThreshold: Int = 2048, val uploadThreshold: Int = 2048, val patience: Int = 60)

@Serializable
enum class SeedingOrder { queue, need }

/**
 * A time on some days when something else applies. Days are 1 for Sunday to 7 for Saturday, times are minutes after midnight,
 * and an end at or before the start is on the next day. Empty `categories` is every transfer.
 */
@Serializable
data class TimePlan(
  val id: String,
  val name: String = "",
  val isEnabled: Boolean = true,
  val days: Set<Int> = emptySet(),
  val start: Int = 0,
  val end: Int = 0,
  val action: PlanAction = PlanAction(PlanAction.Kind.alternativeSpeeds),
  val categories: List<String> = emptyList(),
)

/** What a plan does. Limits are bytes per second; a missing one is no limit that way. */
@Serializable
data class PlanAction(val kind: Kind, val download: Int? = null, val upload: Int? = null) {
  @Serializable
  enum class Kind { alternativeSpeeds, limits, pause }
}

/** When transfers may run on this device. All of them have to be met. */
@Serializable
data class RunConditions(
  /** On Wi-Fi, only these networks, by name. Empty is any. */
  val onlyNetworks: List<String> = emptyList(),
  val avoidedNetworks: List<String> = emptyList(),
  val mobileData: MobileDataRule = MobileDataRule(),
  val allowsRoaming: Boolean = false,
  val onlyWhileCharging: Boolean = false,
  /** From 0 to 1, below which transfers wait unless the device is plugged in. */
  val minimumBattery: Double? = null,
  val heat: HeatRule = HeatRule.critical,
  /** Transfers only run once the screen was off this many seconds. */
  val idleSeconds: Int? = null,
)

/** {"kind":"allowed"}, {"kind":"never"}, or {"kind":"limited","bytes":…,"resetDay":…}, a month starting on that day. */
@Serializable
data class MobileDataRule(val kind: Kind = Kind.allowed, val bytes: Long? = null, val resetDay: Int? = null) {
  @Serializable
  enum class Kind { allowed, never, limited }
}

@Serializable
enum class HeatRule { serious, critical, never }

/** Why a transfer waits, or why everything does, with the engine's own words in `message`. Dates are seconds since 1970. */
@Serializable
data class WaitReason(
  /** "queue", "timePlan", "heat", "lowBattery", "notCharging", "roaming", "mobileData", "dataLimit", "otherNetwork", "avoidedNetwork",
   * "networkNameUnknown" or "inUse". */
  val kind: String = "",
  val message: String = "",
  /** For "queue": "download", "seed", "any" or "category", and how many of those run at the same time. */
  val slot: String? = null,
  val limit: Int? = null,
  /** For "timePlan", when it ends, if that's within a week. */
  val until: Double? = null,
  /** For "dataLimit", when the next month of the data plan begins. */
  val resets: Double? = null,
)

/** The mobile data that Swirl used in this month of the data plan, in bytes. */
@Serializable
data class MobileDataUse(val used: Long = 0, val limit: Long? = null, val since: Double = 0.0, val resets: Double = 0.0)

/** What moved on one day, for one category and one tracker. "" is none; "*" collects what didn't fit into that day's rows. */
@Serializable
data class HistoryEntry(
  val day: String = "",
  val category: String = "",
  val tracker: String = "",
  val downloaded: Long = 0,
  val uploaded: Long = 0,
  val finished: Int = 0,
)

@Serializable
data class HistoryList(val entries: List<HistoryEntry> = emptyList())

/** From when to when the same plans apply. */
@Serializable
data class PlanSpan(val start: Double = 0.0, val end: Double = 0.0, val active: List<String> = emptyList())

@Serializable
data class PlanTimeline(val spans: List<PlanSpan> = emptyList())

@Serializable
data class ExportedFile(val path: String = "")
