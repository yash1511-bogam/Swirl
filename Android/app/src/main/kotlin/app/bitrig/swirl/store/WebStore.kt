package app.bitrig.swirl.store

import app.bitrig.swirl.engine.AddedDownloads
import app.bitrig.swirl.engine.LinkFacts
import app.bitrig.swirl.engine.LinkSummary
import app.bitrig.swirl.engine.PageLinks
import app.bitrig.swirl.engine.PageOffered
import app.bitrig.swirl.engine.WebDownload
import app.bitrig.swirl.engine.WebState
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow

/** What the add sheet chose for new web downloads. What's left out, the category rules and the settings decide. */
data class WebOptions(
  val place: SaveLocation? = null,
  val category: String? = null,
  /** For a single file. */
  val name: String? = null,
  val checksum: String? = null,
  /** Other addresses of the same single file. */
  val mirrors: List<String> = emptyList(),
  val user: String? = null,
  val password: String? = null,
  val cookies: String? = null,
  val headers: Map<String, String> = emptyMap(),
  /** The most connections to one server. */
  val connections: Int? = null,
  /** Bytes per second. */
  val speedLimit: Int? = null,
  /** Lets a service that can download files itself do so. */
  val serviceFetches: Boolean = false,
  val paused: Boolean? = null,
  /** The person typed the address, so it may be in the same network. */
  val typed: Boolean = false,
  /** The page the links are on. */
  val page: String? = null,
) {
  internal fun arguments(): Array<Pair<String, Any?>> = arrayOf(
    "save" to place?.toJson(), "category" to category, "name" to name, "checksum" to checksum, "mirrors" to mirrors.ifEmpty { null },
    "user" to user, "password" to password, "cookies" to cookies, "headers" to headers.ifEmpty { null }, "connections" to connections,
    "speedLimit" to speedLimit, "serviceFetches" to serviceFetches, "paused" to paused, "typed" to typed, "page" to page,
  )
}

/** Ordinary downloads from the web, the third kind of transfer: see Engine+Web.swift. */
class WebStore(private val context: StoreContext) {
  private val current = MutableStateFlow(WebState())
  val state: StateFlow<WebState> = current
  /** Whether a screen shows `WebState.pageOffer`. Until one does, a page goes to the media downloader, which looks at it. */
  var showsOffers = false

  internal fun apply(state: WebState) { current.value = state }

  fun find(id: String): WebDownload? = current.value.downloads.firstOrNull { it.id == id }

  /** What a link is, as the engine's one place for that decides it. With `quick`, a page of a well-known video site is answered without asking its server. */
  suspend fun inspect(link: String, typed: Boolean = false, quick: Boolean = false): LinkFacts =
    context.client.call(LinkFacts.serializer(), "web.inspect", "url" to link, "typed" to typed, "quick" to quick)

  /** How many links some text has, with numbered series written out, and a few of their names. */
  suspend fun links(text: String): LinkSummary = context.client.call(LinkSummary.serializer(), "web.links", "text" to text)

  /** Hands a link to whoever takes what it is. `kind` is what the person chose instead, from `LinkFacts.alternatives`. */
  fun open(link: String, kind: String? = null, options: WebOptions = WebOptions()) =
    context.perform { call("web.open", "url" to link, "as" to kind, *options.arguments()) }

  /** The links in some text, with numbered series written out: the first says what they all are. */
  fun openText(text: String, options: WebOptions = WebOptions()) = context.perform { call("web.open", "text" to text, *options.arguments()) }

  suspend fun add(links: List<String>, options: WebOptions = WebOptions()): List<String> =
    context.client.call(AddedDownloads.serializer(), "web.add", "urls" to links, *options.arguments()).ids

  /** The links in some text, also numbered series such as file[01-20].zip. */
  suspend fun addText(text: String, options: WebOptions = WebOptions()): List<String> =
    context.client.call(AddedDownloads.serializer(), "web.add", "text" to text, *options.arguments()).ids

  /** The files a Metalink file lists, or those of them that are named. */
  suspend fun addMetalink(link: String, names: List<String>? = null, options: WebOptions = WebOptions()): List<String> =
    context.client.call(AddedDownloads.serializer(), "web.addMetalink", "url" to link, "names" to names, *options.arguments()).ids

  suspend fun pageLinks(link: String, typed: Boolean = false): PageLinks =
    context.client.call(PageLinks.serializer(), "web.pageLinks", "url" to link, "typed" to typed)

  /** The files of these kinds that a page links to. */
  suspend fun addPage(link: String, kinds: Set<String>, options: WebOptions = WebOptions()): List<String> =
    context.client.call(AddedDownloads.serializer(), "web.addPage", "url" to link, "kinds" to kinds.toList(), *options.arguments()).ids

  /** Offers the files a page links to, to be chosen by kind (`WebState.pageOffer`), with what the add sheet chose. False if it links to none. */
  suspend fun offerPage(link: String, options: WebOptions = WebOptions()): Boolean =
    context.client.call(PageOffered.serializer(), "web.offerPage", "url" to link, *options.arguments()).offered

  /** Adds the offered page's files of these kinds. */
  suspend fun takeOffer(kinds: Set<String>): List<String> = context.client.call(AddedDownloads.serializer(), "web.takeOffer", "kinds" to kinds.toList()).ids

  fun dismissOffer() = context.perform { call("web.dismissOffer") }

  /** Another address of the same file, for a download that's there already. It never gets the download's sign-in. */
  suspend fun addMirror(id: String, link: String) { context.client.call("web.addMirror", "id" to id, "url" to link) }

  /**
   * A new address for a download's file, such as one from the website once its link expired. It's only used once it shows the same file, and then the
   * download goes on where it stopped; otherwise the engine says why. `typed` lets it be in the same network.
   */
  suspend fun replaceLink(id: String, link: String, typed: Boolean = true) { context.client.call("web.replaceLink", "id" to id, "url" to link, "typed" to typed) }

  fun pause(id: String) = context.perform { call("web.pause", "id" to id) }
  fun resume(id: String) = context.perform { call("web.resume", "id" to id) }
  fun retry(id: String) = context.perform { call("web.retry", "id" to id) }
  /** Throws away what arrived, and begins again. */
  fun startOver(id: String) = context.perform { call("web.startOver", "id" to id) }
  fun reveal(id: String) = context.perform { call("web.reveal", "id" to id) }
  /** With `deleteFile`, its file goes too, also from the cloud. An unfinished one always goes. */
  fun remove(id: String, deleteFile: Boolean = false) = context.perform { call("web.remove", "id" to id, "deleteFile" to deleteFile) }
  fun removeFinished() = context.perform { call("web.removeFinished") }
  fun pauseAll() = context.perform { call("web.pauseAll") }
  fun resumeAll() = context.perform { call("web.resumeAll") }
  fun move(id: String, to: Int) = context.perform { call("web.move", "id" to id, "to" to to) }
  /** Bytes per second of its own, or null for none. */
  fun setSpeedLimit(id: String, limit: Int?) = context.perform { call("web.setSpeedLimit", "id" to id, "limit" to limit) }
  /** A finished file is checked against it at once. */
  suspend fun addChecksum(id: String, checksum: String) { context.client.call("web.addChecksum", "id" to id, "checksum" to checksum) }
  /** Kept only in the engine's encrypted store, and only ever sent to the download's own server. */
  fun setSignIn(id: String, user: String?, password: String?, cookies: String? = null, headers: Map<String, String> = emptyMap()) =
    context.perform { call("web.setSignIn", "id" to id, "user" to user, "password" to password, "cookies" to cookies, "headers" to headers.ifEmpty { null }) }
}
