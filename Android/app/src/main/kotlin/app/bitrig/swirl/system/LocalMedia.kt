package app.bitrig.swirl.system

import android.content.Context
import android.media.MediaExtractor
import android.media.MediaFormat
import android.media.MediaMetadataRetriever
import android.net.Uri
import app.bitrig.swirl.engine.MediaInfo
import java.io.File
import java.util.UUID

/** Films and songs that another app hands over. */
object LocalMedia {
  private val endings = setOf(
    "mp4", "m4v", "mov", "mkv", "webm", "avi", "flv", "wmv", "mpg", "mpeg", "ts", "m2ts", "3gp", "ogv",
    "mp3", "m4a", "aac", "flac", "wav", "aiff", "aif", "alac", "opus", "ogg", "oga", "wma", "amr", "mka", "weba")

  /** Many apps don't say what they share, so its name counts, too. */
  fun isMedia(type: String?, name: String): Boolean =
    type?.startsWith("video/") == true || type?.startsWith("audio/") == true || type == "application/ogg" || name.substringAfterLast('.', "").lowercase() in endings

  /** A copy in a folder of its own. The other app only lends its file for as long as this one is open. */
  fun copy(context: Context, uri: Uri, name: String): File {
    val folder = File(context.cacheDir, "incoming/${UUID.randomUUID()}").apply { mkdirs() }
    val file = File(folder, name.replace('/', ' ').ifBlank { "Media" })
    try {
      context.contentResolver.openInputStream(uri)!!.use { input -> file.outputStream().use { input.copyTo(it, 1 shl 18) } }
    } catch (e: Exception) {
      folder.deleteRecursively()
      throw e
    }
    return file
  }

  /** What Android knows about it. Null for a file it can't read, which doesn't have to mean that nobody can. */
  fun info(file: File): MediaInfo? = runCatching {
    MediaMetadataRetriever().use { reader ->
      reader.setDataSource(file.path)
      fun value(key: Int) = reader.extractMetadata(key)
      val hasVideo = value(MediaMetadataRetriever.METADATA_KEY_HAS_VIDEO) == "yes"
      if (!hasVideo && value(MediaMetadataRetriever.METADATA_KEY_HAS_AUDIO) != "yes") return null
      // Films from a phone are often upright. They're called by their shorter side, like others.
      val height = listOfNotNull(value(MediaMetadataRetriever.METADATA_KEY_VIDEO_WIDTH)?.toIntOrNull(), value(MediaMetadataRetriever.METADATA_KEY_VIDEO_HEIGHT)?.toIntOrNull()).minOrNull()
      val picture = if (hasVideo) picture(file) else null
      MediaInfo(
        file.nameWithoutExtension, value(MediaMetadataRetriever.METADATA_KEY_ARTIST), value(MediaMetadataRetriever.METADATA_KEY_DURATION)?.toDoubleOrNull()?.let { it / 1000 }?.takeIf { it > 0 },
        Uri.fromFile(file).toString(), if (hasVideo && height != null && height >= 100) listOf(MediaInfo.Quality(height, picture?.second, file.length())) else emptyList(), hasVideo,
        compatibleHeight = height?.takeIf { picture?.first == MediaFormat.MIMETYPE_VIDEO_AVC })
    }
  }.getOrNull()

  /** The kind of its picture, and how many there are in a second. */
  private fun picture(file: File): Pair<String?, Int?>? = runCatching {
    val reader = MediaExtractor()
    try {
      reader.setDataSource(file.path)
      (0 until reader.trackCount).map(reader::getTrackFormat).firstOrNull { it.getString(MediaFormat.KEY_MIME)?.startsWith("video/") == true }
        ?.let { it.getString(MediaFormat.KEY_MIME) to if (it.containsKey(MediaFormat.KEY_FRAME_RATE)) it.getInteger(MediaFormat.KEY_FRAME_RATE) else null }
    } finally {
      reader.release()
    }
  }.getOrNull()
}
