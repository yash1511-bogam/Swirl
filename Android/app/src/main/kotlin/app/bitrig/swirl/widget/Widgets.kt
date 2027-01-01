package app.bitrig.swirl.widget

import android.appwidget.AppWidgetManager
import android.content.ComponentName
import android.content.Context
import android.os.Build
import android.os.PowerManager
import androidx.core.content.edit
import androidx.glance.ExperimentalGlanceApi
import androidx.glance.appwidget.GlanceAppWidgetManager
import androidx.glance.appwidget.runComposition
import app.bitrig.swirl.engine.Activity
import app.bitrig.swirl.engine.EngineClient
import app.bitrig.swirl.engine.MediaItem
import app.bitrig.swirl.engine.Torrent
import app.bitrig.swirl.engine.remote.RemoteRight
import app.bitrig.swirl.store.Swirl
import app.bitrig.swirl.store.Transfers
import app.bitrig.swirl.system.attempt
import app.bitrig.swirl.system.trace
import app.bitrig.swirl.ui.transfers.Moving
import app.bitrig.swirl.ui.transfers.downloadRate
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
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
  /** The paired server it's about, by its ID, or null for this phone (WidgetPlaces.kt). */
  val place: String? = null,
  /** The server's name, and what this phone may do there: "look", "add", "control" or "manage". */
  val server: String? = null,
  val rights: String? = null,
  /** When a server's summary that isn't current was last known to be the server's. */
  val asOf: Long? = null,
  /** The server it was set to show isn't paired any more. */
  val isGone: Boolean = false,
) {
  /** A server that only lets this phone look gets no buttons that would change it. Its speed limits are its settings. */
  val mayControl: Boolean get() = WidgetPlaces.allows(rights, RemoteRight.control)
  val mayManage: Boolean get() = WidgetPlaces.allows(rights, RemoteRight.manage)

  /** No longer what's true now: nothing moves, and when it was known stays. */
  fun old() = copy(download = 0.0, upload = 0.0, transfers = transfers.map { it.copy(upload = 0.0, eta = null, isMoving = false) }, asOf = asOf ?: updated)

  /** @property isUnknown Whether it isn't known yet how large it is. */
  @Serializable
  data class Row(
    val id: String, val name: String, val progress: Double, val upload: Double, val eta: Double?, val isPaused: Boolean, val isComplete: Boolean, val isUnknown: Boolean = false,
    val isMedia: Boolean = false, val isConverting: Boolean = false, val isMoving: Boolean = false,
  )

  /** Speeds that nothing has updated for a while mean that the app stopped without saying so. What doesn't move doesn't arrive, either. */
  fun now(time: Long = System.currentTimeMillis()) =
    if (time - updated > 150_000) copy(download = 0.0, upload = 0.0, transfers = transfers.map { it.copy(upload = 0.0, eta = null, isMoving = false) }) else this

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

/**
 * Keeps widgets up to date. They're drawn right here and handed to Android, rather than in one of Glance's sessions: such a session only shows
 * what there was when it began, and Android allows it less and less time during a long download.
 */
object Widgets {
  private var lastSignature = ""
  private var lastDrawn = 0L
  private val drawing = Mutex()

  private fun file(context: Context) = context.getSharedPreferences("widgets", Context.MODE_PRIVATE)

  fun read(context: Context): WidgetState? =
    file(context).getString("state", null)?.let { runCatching { EngineClient.json.decodeFromString(WidgetState.serializer(), it) }.getOrNull() }

  private fun write(context: Context, state: WidgetState) = file(context).edit { putString("state", EngineClient.json.encodeToString(WidgetState.serializer(), state)) }

  /** Draws them right away when something started, stopped or finished, and every other second while its progress can be seen. */
  fun publish(context: Context, swirl: Swirl, isAppVisible: Boolean) {
    // A server's, while one is shown, with its name and how current it is.
    val state = WidgetPlaces.labelled(swirl, state(swirl))
    val signature = state.transfers.joinToString { "${it.id}${it.isPaused}${it.isComplete}${it.isUnknown}" } + state.isSlow + (state.download >= 1) + (state.upload >= 1) + state.finished +
      state.place + state.rights + (state.asOf != null)
    val now = System.currentTimeMillis()
    val isNews = signature != lastSignature
    if (!isNews && now - lastDrawn < pause(context, state, isAppVisible)) return
    lastSignature = signature
    lastDrawn = now
    write(context, state)
    WidgetPlaces.publish(context, swirl, state)
    // One that's still being drawn is followed by the next one.
    if (isNews || !drawing.isLocked) swirl.scope.launch { draw(context) }
  }

  /** How long the same transfers stay as they were drawn last. */
  private fun pause(context: Context, state: WidgetState, isAppVisible: Boolean) = when {
    state.download < 1 && state.upload < 1 && state.transfers.none { it.isMoving } -> 60_000
    !context.getSystemService(PowerManager::class.java).isInteractive -> 60_000
    // The app covers them, except beside another one.
    isAppVisible -> 10_000
    else -> 2_000
  }

  suspend fun refresh(context: Context) {
    lastDrawn = 0
    val swirl = Swirl.get(context)
    if (swirl.transfers.state.value.hasLoaded) {
      val state = WidgetPlaces.labelled(swirl, state(swirl))
      write(context, state)
      WidgetPlaces.publish(context, swirl, state)
    }
    draw(context)
  }

  @OptIn(ExperimentalGlanceApi::class)
  private suspend fun draw(context: Context) = drawing.withLock {
    withContext(Dispatchers.Default) {
      val system = AppWidgetManager.getInstance(context)
      val manager = GlanceAppWidgetManager(context)
      for ((receiver, widget) in listOf(
        TransfersWidgetReceiver::class.java to TransfersWidget(), SpeedsWidgetReceiver::class.java to SpeedsWidget(),
        RemainingWidgetReceiver::class.java to RemainingWidget(), SlowWidgetReceiver::class.java to SlowWidget(),
      )) {
        for (id in system.getAppWidgetIds(ComponentName(context, receiver))) attempt {
          system.updateAppWidget(id, widget.runComposition(context, manager.getGlanceIdBy(id)).first())
        }
      }
    }
  }

  /** Pictures of the widgets with sample transfers, which Android shows where widgets are chosen. */
  suspend fun offerPreviews(context: Context) {
    if (Build.VERSION.SDK_INT < 35) return
    val manager = GlanceAppWidgetManager(context)
    attempt {
      val answers = listOf(TransfersWidgetReceiver::class, SpeedsWidgetReceiver::class, RemainingWidgetReceiver::class, SlowWidgetReceiver::class).map { manager.setWidgetPreviews(it) }
      trace { "Widget previews: $answers" }
    }
  }

  internal fun state(swirl: Swirl) = state(swirl.transfers.state.value, swirl.media.items.value, swirl.settings.values.alternativeSpeedsEnabled, swirl.settings.values.widgetsIncludeCompleted)

  /** Videos and music count as much as torrents do. */
  internal fun state(state: Transfers, media: List<MediaItem>, isSlow: Boolean, includesFinished: Boolean): WidgetState {
    val moving = Moving.of(state, media)
    val rows = state.torrents.filter { !it.isComplete || it.activity.isActive }.map {
      val rank = if (it.activity == Activity.downloading) 0 else if (it.activity.isActive) 1 else 2
      Ranked(rank, it.downloadRate + it.uploadRate, WidgetState.Row(it.id, it.name, it.progress, it.uploadRate, it.eta, it.activity.isResting, it.isComplete, !it.hasMetadata, isMoving = it.activity.isActive))
    } + media.filter { it.state != MediaItem.State.finished }.map {
      val isConverting = it.state == MediaItem.State.converting
      Ranked(
        if (it.isRunning) 0 else 2, it.bytesPerSecond,
        WidgetState.Row(it.id, it.title, if (isConverting) 1.0 else it.fraction ?: 0.0, 0.0, it.eta, !it.isActive, false, !isConverting && it.fraction == null, true, isConverting, it.isRunning))
    }
    fun count(test: (Torrent) -> Boolean) = state.torrents.count(test)
    val running = media.count { it.isRunning }
    val finished = state.torrents.mapNotNull { torrent -> torrent.completedDate?.let { it to torrent.name } }.sortedByDescending { it.first }.map { it.second }
    return WidgetState(
      System.currentTimeMillis(), downloadRate(state, media), state.statistics.uploadRate, count { it.activity.isActive } + running,
      count { it.activity == Activity.downloading || it.activity == Activity.fetchingMetadata } + running, count { it.activity == Activity.seeding },
      count { it.activity.isQueued } + media.count { it.state == MediaItem.State.waiting }, count { it.activity == Activity.paused || it.activity == Activity.stopped } + media.count { it.state == MediaItem.State.paused },
      count { it.isComplete } + media.count { it.state == MediaItem.State.finished }, moving.progress.takeIf { moving.isDownloading }, isSlow,
      rows.sortedWith(compareBy<Ranked> { it.rank }.thenByDescending { it.rate }).take(8).map { it.row }, if (includesFinished) finished.take(4) else emptyList())
  }

  private class Ranked(val rank: Int, val rate: Double, val row: WidgetState.Row)
}
