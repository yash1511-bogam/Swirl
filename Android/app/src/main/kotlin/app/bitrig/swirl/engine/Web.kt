package app.bitrig.swirl.engine

import kotlinx.serialization.Serializable

/** What a link leads to, as the engine's one place for that decides it (`web.inspect`), on every device the same. */
@Serializable
data class LinkFacts(
  /** "magnet", "torrent", "metalink", "videoPage", "page" or "file". */
  val kind: String = "file",
  /** What else it could be, for the person to choose instead. */
  val alternatives: List<String> = emptyList(),
  /** Who takes it: "torrents", "media", "webDownloads" or "pageFiles". */
  val handler: String = "webDownloads",
  /** Where it leads, after redirects. */
  val url: String = "",
  val name: String? = null,
  val type: String? = null,
  val size: Long? = null,
  /** Whether a download of it can go on after a pause. */
  val canContinue: Boolean? = null,
  /** False when the server couldn't be asked, and the kind is a guess from the address. */
  val isConfirmed: Boolean = false,
  /** Why the server couldn't be asked, in the person's language. */
  val problem: String? = null,
)

/** One of the places a web download comes from: its own server, or a mirror. */
@Serializable
data class WebSource(
  val host: String = "",
  /** "unused", "inUse", "waiting" or "dropped". */
  val state: String = "unused",
  val connections: Int = 0,
  val speed: Double = 0.0,
  val received: Long = 0,
  val errors: Int = 0,
  val problem: String? = null,
  /** What its web server said proves the file is the same: an ETag, and a time in seconds since 1970. */
  val etag: String? = null,
  val lastModified: Double? = null,
)

/** One open connection of a web download, with the part of the file it loads. */
@Serializable
data class WebLane(val host: String = "", val speed: Double = 0.0, val position: Long = 0, val end: Long? = null, val transport: String? = null)

/** The links in pasted text with numbered series written out, for a preview: how many, the first few names and the last (`web.links`). */
@Serializable
data class LinkSummary(val count: Int = 0, val magnets: Int = 0, val first: String? = null, val names: List<String> = emptyList(), val hidden: Int = 0, val last: String? = null)

/** A web download, the third kind of transfer, as Engine+Web.swift sends it. Times are seconds since 1970. */
@Serializable
data class WebDownload(
  val id: String,
  val url: String = "",
  val name: String = "",
  val state: State = State.queued,
  val size: Long? = null,
  val received: Long = 0,
  /** Bytes per second. */
  val speed: Double = 0.0,
  val timeLeft: Double? = null,
  /** 0 to 1, where the size is known. */
  val progress: Double? = null,
  val connections: Int = 0,
  /** "h3", "h2" or "http/1.1". */
  val transport: String? = null,
  /** Each open connection, with its speed. */
  val lanes: List<WebLane> = emptyList(),
  val sources: List<WebSource> = emptyList(),
  /** How far the check is, 0 to 1, while it's checking. */
  val checked: Double? = null,
  /** Whether what's there survives a pause. */
  val canContinue: Boolean = true,
  /** The file on this device: the unfinished one while it loads, the finished one afterwards. */
  val path: String? = null,
  /** Where it's going instead, in words, such as "Backblaze B2 › Films". */
  val place: String? = null,
  val cloud: CloudLocation? = null,
  val type: String? = null,
  /** "pending", "matched", "nothingToCheck" or "fetchedByDestination", with `checkMessage` saying it in words. */
  val check: String = "pending",
  val checkMessage: String? = null,
  /** The same in a few words, for the card: "Checked with SHA-256 from the server". */
  val checkLine: String? = null,
  val warnings: List<String> = emptyList(),
  val error: String? = null,
  /** It stopped because the server wants a name and password, or didn't take the ones it got. */
  val asksForSignIn: Boolean = false,
  /** Why nothing moves, in words. */
  val reason: String? = null,
  val added: Double = 0.0,
  val finished: Double? = null,
  val position: Int = 0,
  val category: String? = null,
  val hasSignIn: Boolean = false,
  /** It waits while the queue's conditions hold back every transfer. */
  val isHeld: Boolean = false,
  /** The service downloads it itself, so it doesn't pass through this device. */
  val serviceFetches: Boolean = false,
  /** Bytes per second of its own, besides the limits for everything, or null for none (`web.setSpeedLimit`). */
  val speedLimit: Long? = null,
  /** What the category did once it was done, and what went wrong with that. */
  val results: List<String> = emptyList(),
  val problems: List<String> = emptyList(),
) {
  @Serializable
  enum class State { queued, connecting, downloading, paused, checking, done, failed }

  val canPause get() = state == State.queued || state == State.connecting || state == State.downloading || isHeld
  val canResume get() = state == State.paused && !isHeld || state == State.failed
  val isRunning get() = state == State.connecting || state == State.downloading || state == State.checking
}

/** The `web` event: every web download in the queue's order, what holds them all back now, if anything does, and a page whose files wait to be chosen. */
@Serializable
data class WebState(val downloads: List<WebDownload> = emptyList(), val waiting: WaitReason? = null, val hasLoaded: Boolean = false, val pageOffer: PageOffer? = null)

/** A page that isn't a video page, whose linked files wait to be chosen by kind (`web.offerPage`, `web.takeOffer`). */
@Serializable
data class PageOffer(val page: String, val links: List<PageLink> = emptyList(), val kinds: List<String> = emptyList())

/** A file that a page links to, of a kind such as "archive" or "video". */
@Serializable
data class PageLink(val url: String, val name: String = "", val text: String? = null, val kind: String = "")

/** The files a page links to, and their kinds with the most common first (`web.pageLinks`). */
@Serializable
data class PageLinks(val links: List<PageLink> = emptyList(), val kinds: List<String> = emptyList())

@Serializable
data class AddedDownloads(val ids: List<String> = emptyList())

@Serializable
data class PageOffered(val offered: Boolean = false)
