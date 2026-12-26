package app.bitrig.swirl.ui

import androidx.annotation.DrawableRes
import androidx.annotation.StringRes
import app.bitrig.swirl.R
import app.bitrig.swirl.engine.Activity
import app.bitrig.swirl.engine.Torrent
import app.bitrig.swirl.store.SortKey

/** Which transfers are shown. */
sealed interface Filter {
  fun matches(torrent: Torrent): Boolean

  enum class Kind(@param:StringRes val title: Int, @param:DrawableRes val icon: Int) : Filter {
    All(R.string.all_transfers, R.drawable.ic_inbox),
    Downloading(R.string.downloading, R.drawable.ic_arrow_circle_down),
    Seeding(R.string.seeding, R.drawable.ic_arrow_circle_up),
    Completed(R.string.completed, R.drawable.ic_check_circle),
    Active(R.string.active, R.drawable.ic_bolt),
    Paused(R.string.paused, R.drawable.ic_pause_circle),
    Queued(R.string.queued, R.drawable.ic_schedule),
    Checking(R.string.checking, R.drawable.ic_sync),
    Errors(R.string.errors, R.drawable.ic_warning);

    override fun matches(torrent: Torrent) = when (this) {
      All -> true
      Downloading -> torrent.activity == Activity.downloading || torrent.activity == Activity.fetchingMetadata || torrent.activity == Activity.queuedForDownload
      Seeding -> torrent.activity == Activity.seeding
      Completed -> torrent.isComplete
      Active -> torrent.downloadRate >= 1 || torrent.uploadRate >= 1 || torrent.activity == Activity.checking || torrent.activity == Activity.fetchingMetadata
      Paused -> torrent.activity == Activity.paused || torrent.activity == Activity.stopped
      Queued -> torrent.activity.isQueued
      Checking -> torrent.activity == Activity.checking
      Errors -> torrent.activity == Activity.error
    }
  }

  data class Label(val name: String) : Filter {
    override fun matches(torrent: Torrent) = name in torrent.labels
  }

  data class Tracker(val host: String) : Filter {
    override fun matches(torrent: Torrent) = host in torrent.trackerHosts
  }
}

val SortKey.title: Int
  @StringRes get() = when (this) {
    SortKey.queue -> R.string.sort_queue
    SortKey.title -> R.string.sort_name
    SortKey.progress -> R.string.sort_progress
    SortKey.priority -> R.string.priority
    SortKey.status -> R.string.sort_status
    SortKey.size -> R.string.sort_size
    SortKey.downloadRate -> R.string.sort_download
    SortKey.uploadRate -> R.string.sort_upload
    SortKey.eta -> R.string.sort_eta
    SortKey.seeds -> R.string.sort_seeds
    SortKey.peers -> R.string.sort_peers
    SortKey.ratio -> R.string.sort_ratio
    SortKey.uploaded -> R.string.sort_uploaded
    SortKey.added -> R.string.sort_added
    SortKey.labels -> R.string.labels
  }

/** Largest, fastest and newest first, but names and the queue from the start. */
fun List<Torrent>.sorted(by: SortKey, isReversed: Boolean): List<Torrent> {
  val order: Comparator<Torrent> = when (by) {
    SortKey.queue -> compareBy { it.queuePosition }
    SortKey.title -> compareBy(String.CASE_INSENSITIVE_ORDER) { it.name }
    SortKey.progress -> compareByDescending { it.progress }
    SortKey.priority -> compareByDescending { it.priority }
    SortKey.status -> compareBy { it.activity }
    SortKey.size -> compareByDescending { it.wantedSize }
    SortKey.downloadRate -> compareByDescending { it.downloadRate }
    SortKey.uploadRate -> compareByDescending { it.uploadRate }
    SortKey.eta -> compareBy { it.eta ?: Double.MAX_VALUE }
    SortKey.seeds -> compareByDescending { it.connectedSeeds }
    SortKey.peers -> compareByDescending { it.connectedPeers }
    SortKey.ratio -> compareByDescending { it.ratio }
    SortKey.uploaded -> compareByDescending { it.uploadedTotal }
    SortKey.added -> compareByDescending { it.addedDate }
    SortKey.labels -> compareBy { it.labels.joinToString(",").ifEmpty { "\uFFFF" } }
  }
  // The queue decides between equals, so rows don't jump around.
  val whole = order.thenBy { it.queuePosition }
  return sortedWith(if (isReversed) whole.reversed() else whole)
}
