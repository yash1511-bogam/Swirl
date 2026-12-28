package app.bitrig.swirl.player

import app.bitrig.swirl.store.PlayAddress
import app.bitrig.swirl.store.Swirl
import java.io.File

/** What the player has. A file that's open can still be read after it was deleted, so somebody has to notice. */
class Playing(val request: PlayRequest, private val address: PlayAddress) {
  private val file = address.url.takeIf { it.startsWith("/") }?.let(::File)
  /** Right after the engine started, its lists are still empty. */
  private var wasListed = false

  /** Whether it was deleted, or taken off its list before all of it was there. What's only off the list goes on playing from its file. */
  fun isGone(swirl: Swirl): Boolean {
    val isListed = isListed(swirl)
    if (isListed) wasListed = true
    if (file == null) return wasListed && !isListed
    if (file.exists()) return false
    // One that was moved is somewhere else, and still open.
    return !isListed || !wasMoved(swirl, file)
  }

  private fun isListed(swirl: Swirl) = when {
    request.torrent != null -> swirl.transfers.find(request.torrent) != null
    request.media != null -> swirl.media.items.value.any { it.id == request.media }
    request.cloud != null -> swirl.cloud.account(request.cloud.account) != null
    else -> true
  }

  private fun wasMoved(swirl: Swirl, file: File): Boolean {
    val folder = request.torrent?.let(swirl.transfers::find)?.savePath?.ifEmpty { null } ?: return false
    return !file.path.startsWith(folder)
  }
}
