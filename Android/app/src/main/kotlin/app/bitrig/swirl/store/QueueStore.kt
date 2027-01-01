package app.bitrig.swirl.store

import app.bitrig.swirl.engine.EngineClient
import app.bitrig.swirl.engine.ExportedFile
import app.bitrig.swirl.engine.HistoryEntry
import app.bitrig.swirl.engine.HistoryList
import app.bitrig.swirl.engine.MobileDataRule
import app.bitrig.swirl.engine.PlanSpan
import app.bitrig.swirl.engine.PlanTimeline
import app.bitrig.swirl.engine.QueueRules
import app.bitrig.swirl.engine.WaitReason
import app.bitrig.swirl.engine.remote.RemoteControl
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import kotlinx.serialization.json.JsonObject

/**
 * The queue's rules (time plans, conditions, slow transfers and the order of seeds), the history of what moved, and the mobile
 * data that was counted. The engine decides with the rules; Kotlin only measures the device (`Conditions`). While a server is shown,
 * `rules` and every call are the server's; this phone's own rules stay at hand for what's about this phone, its conditions.
 */
class QueueStore(private val context: StoreContext, private val settings: SettingsStore, private val remote: RemoteControl? = null) {
  /** The rules of what the screens show: this phone's, or the server's. */
  val rules: QueueRules get() = settings.values.queue

  /**
   * This phone's own rules, also while a server is shown: its conditions are about this phone's network and battery, and its own transfers go
   * by them meanwhile. Null while a server is shown and this phone's engine hasn't said yet.
   */
  val ownRules: QueueRules?
    get() {
      val remote = remote
      return if (remote == null || remote.chosen.value == null) rules else remote.ownSettingsNow()?.let { EngineSettings(it).queue }
    }

  /** Changes the rules: shown at once, and sent to the engine as one value, which it checks before it uses them. */
  fun change(edit: QueueRules.() -> QueueRules) {
    val new = rules.edit()
    if (new != rules) settings.set("queue" to EngineClient.json.encodeToJsonElement(QueueRules.serializer(), new))
  }

  /** Changes this phone's own rules, also while a server is shown. Nothing changes on a guess before this phone's engine has said what it has. */
  fun changeHere(edit: QueueRules.() -> QueueRules) {
    val remote = remote
    if (remote == null || remote.chosen.value == null) return change(edit)
    val own = ownRules ?: return
    val new = own.edit()
    if (new == own) return
    val changes = JsonObject(mapOf("queue" to EngineClient.json.encodeToJsonElement(QueueRules.serializer(), new)))
    context.perform { remote.setHere(changes) }
  }

  /** "Only Wi-Fi": no mobile data at all. Turned off, mobile data is allowed again, without a limit. */
  fun setOnlyWifi(isOn: Boolean) = changeHere {
    copy(conditions = conditions.copy(mobileData = if (isOn) MobileDataRule(MobileDataRule.Kind.never) else MobileDataRule()))
  }

  /** "Pause on low battery": below 20 percent, until the device is plugged in. */
  fun setPausesOnLowBattery(isOn: Boolean) = changeHere { copy(conditions = conditions.copy(minimumBattery = if (isOn) LOW_BATTERY else null)) }

  /** Whether the condition that holds transfers back can be turned off where it's shown. Heat protects the device, and the rules
   * about networks have their own page. */
  fun canAllowAnyway(reason: WaitReason) = reason.kind in ALLOWED_ANYWAY

  /** Turns off the condition that holds transfers back, for "Continue" where it's shown, as on the other devices: of what the screens show. */
  fun allowAnyway(reason: WaitReason) = change { allowing(reason) }

  /** The same for this phone's own transfers, also while a server is shown. */
  fun allowAnywayHere(reason: WaitReason) = changeHere { allowing(reason) }

  private fun QueueRules.allowing(reason: WaitReason): QueueRules = when (reason.kind) {
    "mobileData", "dataLimit" -> copy(conditions = conditions.copy(mobileData = MobileDataRule()))
    "lowBattery" -> copy(conditions = conditions.copy(minimumBattery = null))
    "notCharging" -> copy(conditions = conditions.copy(onlyWhileCharging = false))
    "roaming" -> copy(conditions = conditions.copy(allowsRoaming = true))
    "inUse" -> copy(conditions = conditions.copy(idleSeconds = null))
    else -> this
  }

  /** What moved, by day, category and tracker, from a day on ("2026-03-29"), or all of it. It's kept on the device that moved it only. */
  suspend fun history(since: String? = null): List<HistoryEntry> = context.client.call(HistoryList.serializer(), "history.get", "since" to since).entries

  /** All of the history as a file in this phone's cache, "csv" or "json", for sharing. A server's is made here from its history. */
  suspend fun exportHistory(format: String = "csv"): String = context.client.call(ExportedFile.serializer(), "history.export", "format" to format).path

  fun deleteHistory() = context.perform { call("history.delete") }

  /** Starts counting this month's mobile data again, of what the screens show. */
  fun resetMobileData() = context.perform { call("mobileData.reset") }

  /** The same for this phone's own count, also while a server is shown. */
  fun resetMobileDataHere() {
    val remote = remote
    if (remote == null || remote.chosen.value == null) {
      resetMobileData()
      return
    }
    // What this phone's engine refuses is said in the same dialog as for the count of what's shown.
    context.perform {
      val answer = withContext(Dispatchers.IO) { remote.callHere("mobileData.reset", "{}") }
      remote.failure(answer)?.let { throw it }
    }
  }

  /** What the time plans do between two moments, in seconds since 1970, for a preview of the week. */
  suspend fun timeline(from: Double, to: Double): List<PlanSpan> =
    context.client.call(PlanTimeline.serializer(), "queue.timeline", "from" to from, "to" to to).spans

  companion object {
    /** What "pause on low battery" always meant. */
    const val LOW_BATTERY = 0.2
    private val ALLOWED_ANYWAY = setOf("mobileData", "dataLimit", "lowBattery", "notCharging", "roaming", "inUse")
  }
}
