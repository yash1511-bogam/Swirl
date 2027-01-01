package app.bitrig.swirl.store

import app.bitrig.swirl.engine.EngineClient
import app.bitrig.swirl.engine.ExtraTrackerList
import app.bitrig.swirl.engine.TrackerSettings
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.intOrNull

/** Shows the change right away; the engine's answer follows. */
fun SettingsStore.setTrackers(trackers: TrackerSettings) = set("trackers" to EngineClient.json.encodeToJsonElement(TrackerSettings.serializer(), trackers))

/** The extra trackers' list from its address, as the engine has it (`trackers.extraList`). */
suspend fun Swirl.extraTrackerList(): ExtraTrackerList = call(ExtraTrackerList.serializer(), "trackers.extraList")

/**
 * Fetches the extra trackers' list again now (`trackers.updateExtraList`): from this address, or from the one in the settings without one, which
 * is all a server takes from a device that may only control it.
 */
suspend fun Swirl.updateExtraTrackers(address: String?): ExtraTrackerList = call(ExtraTrackerList.serializer(), "trackers.updateExtraList", "address" to address)

/** Gives one tracker another address in every transfer that has it, and says in how many (`trackers.replace`). */
suspend fun Swirl.replaceTracker(old: String, new: String): Int =
  ((call("trackers.replace", "old" to old, "new" to new) as? JsonObject)?.get("changed") as? JsonPrimitive)?.intOrNull ?: 0
