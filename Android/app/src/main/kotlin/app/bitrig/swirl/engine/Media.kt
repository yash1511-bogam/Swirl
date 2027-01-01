package app.bitrig.swirl.engine

import kotlinx.serialization.Serializable
import kotlinx.serialization.json.JsonElement

@Serializable
enum class MediaKind { video, audio }

@Serializable
enum class VideoFormat(val title: String?) {
  mp4("MP4"), mov("MOV"), mkv("MKV"), webm("WebM"), avi("AVI"), flv("FLV"),

  /** Whatever the site has, without converting. */
  original(null),
}

@Serializable
enum class AudioFormat(val title: String?, val hasBitrate: Boolean) {
  mp3("MP3", true), m4a("M4A", true), wav("WAV", false), flac("FLAC", false), alac("ALAC", false), aac("AAC", true),
  opus("Opus", true), vorbis("OGG", true), original(null, false),
}

@Serializable
data class MediaOptions(
  val kind: MediaKind = MediaKind.video,
  val videoFormat: VideoFormat = VideoFormat.mp4,
  val audioFormat: AudioFormat = AudioFormat.mp3,
  /** The tallest picture to download, or null for the best. */
  val maxHeight: Int? = null,
  /** Kilobits per second, or null for the best. */
  val audioBitrate: Int? = null,
  /** Re-encodes video that many players can't show. The name is from the Mac app. */
  val convertsForQuickTime: Boolean = false,
) {
  companion object {
    val bitrates = listOf(320, 256, 192, 160, 128, 96, 64)
  }
}

/** What a link offers. */
@Serializable
data class MediaInfo(
  val title: String = "",
  val author: String? = null,
  val duration: Double? = null,
  val thumbnail: String? = null,
  /** Tallest first. */
  val qualities: List<Quality> = emptyList(),
  val hasVideo: Boolean = true,
  val isLive: Boolean = false,
  /** The tallest version that plays everywhere. */
  val compatibleHeight: Int? = null,
  /** The videos in a playlist. */
  val entries: List<Entry> = emptyList(),
  val videoStream: String? = null,
  val audioStream: String? = null,
  val lookup: String? = null,
) {
  @Serializable
  data class Quality(val height: Int, val fps: Int? = null, val bytes: Long? = null) {
    val title: String
      get() = buildString {
        append(height).append('p')
        if ((fps ?: 0) > 30) append(fps)
        if (height == 4320) append(" 8K") else if (height == 2160) append(" 4K")
      }
  }

  @Serializable
  data class Entry(val url: String, val title: String? = null, val thumbnail: String? = null)

  /** A playlist's videos differ, so it gets the usual sizes. */
  val choices: List<Quality>
    get() = if (entries.isEmpty()) qualities else listOf(2160, 1440, 1080, 720, 480, 360).map { Quality(it) }

  fun isCompatible(maxHeight: Int?): Boolean {
    val compatible = compatibleHeight ?: return false
    val tallest = qualities.firstOrNull { maxHeight == null || it.height <= maxHeight }?.height ?: compatible
    return compatible >= tallest
  }

  companion object {
    /** Several links as one, so a single choice can apply to all of them. */
    fun combining(all: List<MediaInfo>): MediaInfo {
      all.singleOrNull()?.let { return it }
      val videos = all.filter { it.hasVideo }
      val heights = videos.flatMap { info -> info.choices.map { it.height } }.distinct().sortedDescending()
      return MediaInfo(
        hasVideo = videos.isNotEmpty(),
        qualities = heights.map { height ->
          val bytes = videos.map { info -> if (info.entries.isEmpty()) info.qualities.firstOrNull { it.height <= height }?.bytes else null }
          Quality(height, bytes = if (bytes.any { it == null }) null else bytes.sumOf { it ?: 0 })
        },
        compatibleHeight = if (videos.all { it.isCompatible(null) }) Int.MAX_VALUE else videos.mapNotNull { it.compatibleHeight }.minOrNull(),
      )
    }
  }
}

@Serializable
data class MediaItem(
  val id: String,
  val url: String = "",
  val title: String = "",
  val author: String? = null,
  val duration: Double? = null,
  val thumbnail: String? = null,
  val options: MediaOptions = MediaOptions(),
  val folder: String = "",
  val state: State = State.waiting,
  val fraction: Double? = null,
  val receivedBytes: Long = 0,
  val totalBytes: Long? = null,
  /** The finished file on this device. */
  val file: String? = null,
  val cloud: CloudLocation? = null,
  /** When it was added, in seconds since 1970. */
  val addedAt: Double = 0.0,
  /** What went wrong: words, or the engine's own description of it. */
  val error: JsonElement? = null,
  val errorMessage: String? = null,
  val bytesPerSecond: Double = 0.0,
  val eta: Double? = null,
  val stream: String? = null,
  val lookup: String? = null,
  /** Whether it can be played now: all of it is there, or enough of it to begin with. */
  val canPlay: Boolean = false,
) {
  @Serializable
  enum class State { waiting, downloading, converting, paused, finished, failed }

  val isActive get() = state == State.waiting || state == State.downloading || state == State.converting
  val isRunning get() = state == State.downloading || state == State.converting
}

@Serializable
data class MediaList(val items: List<MediaItem> = emptyList())
