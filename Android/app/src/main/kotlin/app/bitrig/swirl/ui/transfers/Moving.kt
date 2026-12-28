package app.bitrig.swirl.ui.transfers

import app.bitrig.swirl.engine.Activity
import app.bitrig.swirl.engine.MediaItem
import app.bitrig.swirl.engine.Torrent
import app.bitrig.swirl.store.Transfers
import kotlin.math.max

/** Everything that's moving now, together, counted the way ActiveTransfers.swift does it: downloads first, then uploads. */
data class Moving(val items: List<Item>) {
  /**
   * @property progress Null while the size isn't known yet. An upload is on its way to its goal.
   * @property ratio How much of an upload was given back, which is what it shows: its progress would look like that of a download.
   */
  data class Item(
    val id: String, val name: String, val isUpload: Boolean, val progress: Double?, val rate: Double, val goal: Double, val ratio: Double? = null, val isConverting: Boolean = false,
  ) {
    /** Seconds until it's there at its own speed. */
    val eta: Double? get() = if (!isUpload && progress != null && goal > 0 && rate >= 1) goal * (1 - progress) / rate else null
  }

  val isEmpty get() = items.isEmpty()
  val isDownloading get() = items.firstOrNull()?.isUpload == false

  /** Of every download by its size, or of every upload when nothing is downloading. */
  val progress: Double?
    get() {
      val counted = items.filter { it.isUpload != isDownloading && it.progress != null }
      if (counted.isEmpty()) return null
      val goal = counted.sumOf { it.goal }
      val whole = if (goal > 0) counted.sumOf { (it.progress ?: 0.0) * it.goal } / goal else counted.sumOf { it.progress ?: 0.0 } / counted.size
      return whole.coerceIn(0.0, 1.0)
    }

  /** Seconds until every download whose size is known is there, which is never before the slowest of them: what another one leaves doesn't have to go to it. */
  val eta: Double?
    get() {
      val sized = items.filter { !it.isUpload && it.progress != null && it.goal > 0 }
      val left = sized.sumOf { it.goal * (1 - (it.progress ?: 0.0)) }
      val rate = sized.sumOf { it.rate }
      return if (rate >= 1 && left >= 1) max(left / rate, sized.mapNotNull { it.eta }.maxOrNull() ?: 0.0) else null
    }

  companion object {
    /** Slower uploads don't count, or the bar at the bottom would come and go. */
    private const val SLOWEST_UPLOAD = 1024.0

    fun of(state: Transfers, media: List<MediaItem>) = of(state.torrents, media)

    fun of(torrents: List<Torrent>, media: List<MediaItem>) = Moving(
      torrents.filter { it.activity == Activity.downloading || it.activity == Activity.fetchingMetadata }.map {
        Item(it.id, it.name, false, it.progress.takeIf { _ -> it.hasMetadata }, it.downloadRate, if (it.hasMetadata) it.wantedSize.toDouble() else 0.0)
      } + media.filter { it.isRunning }.map {
        Item(it.id, it.title, false, if (it.state == MediaItem.State.converting) 1.0 else it.fraction, it.bytesPerSecond, (it.totalBytes ?: 0).toDouble(), isConverting = it.state == MediaItem.State.converting)
      } + torrents.filter { it.activity == Activity.seeding && it.uploadRate >= SLOWEST_UPLOAD }.map {
        val ratio = it.ratioLimit?.takeIf { limit -> limit > 0 } ?: 1.0
        Item(it.id, it.name, true, it.ratio / ratio, it.uploadRate, it.completedSize * ratio, it.ratio)
      })
  }
}

/** What arrives per second, with videos and music. */
fun downloadRate(state: Transfers, media: List<MediaItem>) = state.statistics.downloadRate + media.sumOf { if (it.isRunning) it.bytesPerSecond else 0.0 }

fun canResumeAny(state: Transfers, media: List<MediaItem>) = state.torrents.any { it.activity.isResting } || media.any { it.state == MediaItem.State.paused || it.state == MediaItem.State.failed }
fun canPauseAny(state: Transfers, media: List<MediaItem>) = state.torrents.any { !it.activity.isResting } || media.any { it.isActive }
