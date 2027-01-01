package app.bitrig.swirl.store

import android.content.Context
import androidx.core.content.edit
import app.bitrig.swirl.engine.EngineClient
import app.bitrig.swirl.engine.MediaOptions
import app.bitrig.swirl.feel.HapticSettings
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.serialization.Serializable

/** The sections of the app, in the order of the tab bar. */
@Serializable
enum class Tab { transfers, media, cloud, feeds, settings }

/** What swiping a transfer sideways can do. */
@Serializable
enum class SwipeAction { pauseOrResume, remove, priority, select, share, none }

@Serializable
enum class SortKey { queue, title, progress, priority, status, size, downloadRate, uploadRate, eta, seeds, peers, ratio, uploaded, added, labels, category }

/** What only a phone has to remember. Everything the Mac app also has is in `EngineSettings`. */
@Serializable
data class PrefValues(
  /** Android's own design with the colours of the wallpaper, instead of the look Swirl has on an iPhone. */
  val usesMaterialYou: Boolean = false,
  val reduceTransparency: Boolean = false,
  /** Highlights on glass follow how the phone is held. */
  val followsTilt: Boolean = true,
  val haptics: HapticSettings = HapticSettings(),
  val swipeRight: SwipeAction = SwipeAction.pauseOrResume,
  val swipeLeft: SwipeAction = SwipeAction.remove,
  /** The sections and the buttons that are used most are on the side of the hand that holds the device. */
  val isLeftHanded: Boolean = false,
  val firstTab: Tab = Tab.transfers,
  val sort: SortKey = SortKey.queue,
  val isSortReversed: Boolean = false,
  val onlyWifi: Boolean = false,
  val pausesOnLowBattery: Boolean = false,
  val keepsScreenOnWhilePlaying: Boolean = true,
  val checksForUpdates: Boolean = true,
  val lastUpdateCheck: Long = 0,
  val hasSeenFilm: Boolean = false,
  val hasFinishedSetup: Boolean = false,
  /** Downloads that finished since the app was last open, for the greeting. */
  val finishedWhileAway: Int = 0,
  /** Paused until there's Wi-Fi or enough battery again, not by the person. */
  val held: Set<String> = emptySet(),
  val heldMedia: Set<String> = emptySet(),
  /** "Only Wi-Fi", "pause on low battery" and what they paused were handed to the engine, which decides since then. */
  val movedConditions: Boolean = false,
  /** Whether anything was moving, to carry on after a restart. */
  val wasMoving: Boolean = false,
  val mediaOptions: MediaOptions = MediaOptions(),
  /** Android's own list of languages starts with version 13. */
  val language: String = "",
  /** Folders outside the usual one that were chosen before. */
  val folders: List<String> = emptyList(),
)

class Prefs(context: Context) {
  private val file = context.getSharedPreferences("swirl", Context.MODE_PRIVATE)
  private val current = MutableStateFlow(read())
  val state: StateFlow<PrefValues> = current.asStateFlow()
  val values get() = current.value

  private fun read() = file.getString(KEY, null)?.let { runCatching { json.decodeFromString(PrefValues.serializer(), it) }.getOrNull() } ?: PrefValues()

  @Synchronized
  fun update(change: PrefValues.() -> PrefValues) {
    val new = current.value.change()
    if (new == current.value) return
    current.value = new
    file.edit { putString(KEY, json.encodeToString(PrefValues.serializer(), new)) }
  }

  /** The engine's settings as they last were, so the first frame already looks right. */
  var lastSettings: String?
    get() = file.getString("settings", null)
    set(value) = file.edit { putString("settings", value) }

  private companion object {
    const val KEY = "values"
    val json = EngineClient.json
  }
}
