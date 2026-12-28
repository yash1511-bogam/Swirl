package app.bitrig.swirl.widget

import android.content.Context
import android.os.Build
import androidx.core.content.edit
import androidx.glance.appwidget.GlanceAppWidgetManager
import androidx.glance.appwidget.updateAll
import app.bitrig.swirl.engine.Activity
import app.bitrig.swirl.engine.EngineClient
import app.bitrig.swirl.engine.Torrent
import app.bitrig.swirl.store.Swirl
import app.bitrig.swirl.system.attempt
import app.bitrig.swirl.system.trace
import app.bitrig.swirl.ui.transfers.Moving
import app.bitrig.swirl.ui.transfers.downloadRate
import kotlinx.coroutines.launch
import kotlinx.serialization.Serializable

/** What widgets show. It's saved, because they're often drawn when the app isn't running. */
@Serializable
data class WidgetState(
  val updated: Long = 0,
  val download: Double = 0.0,
  val upload: Double = 0.0,
  val active: Int = 0,
  val downloading: Int = 0,
  val seeding: Int = 0,
  val queued: Int = 0,
  val paused: Int = 0,
  val completed: Int = 0,
  val progress: Double? = null,
  val isSlow: Boolean = false,
  val transfers: List<Row> = emptyList(),
  val finished: List<String> = emptyList(),
) {
  /** @property isUnknown Whether it isn't known yet how large it is. */
  @Serializable
  data class Row(val id: String, val name: String, val progress: Double, val upload: Double, val eta: Double?, val isPaused: Boolean, val isComplete: Boolean, val isUnknown: Boolean = false)

  /** Speeds that nothing has updated for a while mean that the app stopped without saying so. */
  fun now() = if (System.currentTimeMillis() - updated > 150_000) copy(download = 0.0, upload = 0.0) else this

  companion object {
    /** The same as the Mac widget's, for the widget picker. */
    val sample = WidgetState(
      Long.MAX_VALUE, 8_400_000.0, 1_250_000.0, 3, 2, 1, 1, 1, 12, 0.62, false,
      listOf(
        Row("a", "Ubuntu 26.04 LTS Desktop (arm64)", 0.72, 640_000.0, 412.0, false, false), Row("b", "Blender Studio – Open Movie Collection", 0.41, 220_000.0, 1_830.0, false, false),
        Row("c", "Fedora Workstation 44 Live", 1.0, 390_000.0, null, false, true), Row("d", "Big Buck Bunny (4K, 60 fps)", 0.18, 0.0, null, true, false)),
      listOf("Debian 13 netinst", "Sintel (2010) 1080p"))
  }
}

/** Keeps widgets up to date without drawing them more often than anyone would notice. */
object Widgets {
  private var lastSignature = ""
  private var lastDrawn = 0L

  private fun file(context: Context) = context.getSharedPreferences("widgets", Context.MODE_PRIVATE)

  fun read(context: Context): WidgetState? =
    file(context).getString("state", null)?.let { runCatching { EngineClient.json.decodeFromString(WidgetState.serializer(), it) }.getOrNull() }

  /** Draws them right away when something started, stopped or finished, and once a minute for progress. */
  fun publish(context: Context, swirl: Swirl) {
    val state = state(swirl)
    val signature = state.transfers.joinToString { "${it.id}${it.isPaused}${it.isComplete}" } + state.isSlow + (state.download >= 1) + (state.upload >= 1) + state.finished
    val now = System.currentTimeMillis()
    if (signature == lastSignature && now - lastDrawn < 60_000) return
    lastSignature = signature
    lastDrawn = now
    file(context).edit { putString("state", EngineClient.json.encodeToString(WidgetState.serializer(), state)) }
    swirl.scope.launch { draw(context) }
  }

  suspend fun refresh(context: Context) {
    lastDrawn = 0
    val swirl = Swirl.get(context)
    if (swirl.transfers.state.value.hasLoaded) file(context).edit { putString("state", EngineClient.json.encodeToString(WidgetState.serializer(), state(swirl))) }
    draw(context)
  }

  private suspend fun draw(context: Context) {
    TransfersWidget().updateAll(context)
    SlowWidget().updateAll(context)
  }

  /** Pictures of the widgets with sample transfers, which Android shows where widgets are chosen. */
  suspend fun offerPreviews(context: Context) {
    if (Build.VERSION.SDK_INT < 35) return
    val manager = GlanceAppWidgetManager(context)
    attempt {
      val answers = listOf(manager.setWidgetPreviews(TransfersWidgetReceiver::class), manager.setWidgetPreviews(SlowWidgetReceiver::class))
      trace { "Widget previews: $answers" }
    }
  }

  private fun state(swirl: Swirl): WidgetState {
    val state = swirl.transfers.state.value
    val media = swirl.media.items.value
    val moving = Moving.of(state, media)
    val order = compareBy<Torrent>({ if (it.activity == Activity.downloading) 0 else if (it.activity.isActive) 1 else 2 }, { -(it.downloadRate + it.uploadRate) })
    fun count(test: (Torrent) -> Boolean) = state.torrents.count(test)
    return WidgetState(
      System.currentTimeMillis(), downloadRate(state, media), state.statistics.uploadRate, count { it.activity.isActive },
      count { it.activity == Activity.downloading || it.activity == Activity.fetchingMetadata }, count { it.activity == Activity.seeding }, count { it.activity.isQueued },
      count { it.activity == Activity.paused || it.activity == Activity.stopped }, count { it.isComplete }, moving.progress.takeIf { moving.isDownloading }, swirl.settings.values.alternativeSpeedsEnabled,
      state.torrents.filter { !it.isComplete || it.activity.isActive }.sortedWith(order).take(8)
        .map { WidgetState.Row(it.id, it.name, it.progress, it.uploadRate, it.eta, it.activity.isResting, it.isComplete, !it.hasMetadata) },
      if (!swirl.settings.values.widgetsIncludeCompleted) emptyList() else state.torrents.filter { it.completedDate != null }.sortedByDescending { it.completedDate }.take(4).map { it.name })
  }
}
