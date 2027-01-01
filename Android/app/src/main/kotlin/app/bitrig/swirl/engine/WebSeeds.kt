package app.bitrig.swirl.engine

import kotlinx.serialization.Serializable

/** A web seed of a transfer (BEP 19, or a script of BEP 17), as `torrent.details` sends it in `webSeeds`. */
@Serializable
data class WebSeed(
  val url: String,
  val host: String = "",
  /** "files" for a web server with the torrent's files, "script" for one that hands out pieces. */
  val kind: String = "files",
  /** "torrent", "link" or "person". */
  val origin: String = "torrent",
  val isEnabled: Boolean = true,
  val state: State = State.idle,
  /** The state in the person's language, from the engine. */
  val stateText: String = "",
  val downloadRate: Double = 0.0,
  val downloaded: Long = 0,
  val connections: Int = 0,
  /** Why it waits or isn't used, in the person's language. */
  val message: String? = null,
  /** When it's tried again, in seconds since 1970. */
  val retryDate: Double? = null,
) {
  @Serializable
  enum class State { off, idle, connecting, downloading, waiting, failed }

  val isScript get() = kind == "script"
}
