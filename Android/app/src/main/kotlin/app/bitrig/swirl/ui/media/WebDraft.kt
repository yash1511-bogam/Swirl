package app.bitrig.swirl.ui.media

import android.util.Base64
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.core.net.toUri
import app.bitrig.swirl.engine.EngineException
import app.bitrig.swirl.engine.LinkFacts
import app.bitrig.swirl.engine.LinkSummary
import app.bitrig.swirl.engine.PageLink
import app.bitrig.swirl.engine.PageLinks
import app.bitrig.swirl.store.SaveLocation
import app.bitrig.swirl.store.WebOptions
import app.bitrig.swirl.store.WebStore
import app.bitrig.swirl.ui.AppModel
import kotlinx.coroutines.CancellationException

/**
 * What the link field found in pasted text, before anything is added, the same as `LinkDraft` on Apple's devices: how many
 * links there are with numbered series written out, what the first of them is, which the engine asks its server (`web.inspect`),
 * what the person takes them as instead, a page's files to choose by kind, and the choices for files. Video and audio go on to
 * the media downloader's lookup in `ComposerModel`, as before.
 */
class WebDraft {
  var summary by mutableStateOf<LinkSummary?>(null)
    private set
  var facts by mutableStateOf<LinkFacts?>(null)
    private set
  /** What the person takes the links as instead of what was found. */
  var choice by mutableStateOf<String?>(null)
    private set
  var isInspecting by mutableStateOf(false)
    private set
  var page by mutableStateOf<PageLinks?>(null)
    private set
  var isReadingPage by mutableStateOf(false)
    private set
  var pageProblem by mutableStateOf<String?>(null)
    private set
  /** The kinds of the page's files that are chosen, such as "archive". */
  var pageKinds by mutableStateOf(emptySet<String>())
  var name by mutableStateOf("")
  /** Other addresses of the same file, one per line. */
  var mirrors by mutableStateOf("")
  var checksum by mutableStateOf("")
  var user by mutableStateOf("")
  var password by mutableStateOf("")
  var cookies by mutableStateOf("")
  /** One per line, as "Name: value". */
  var headers by mutableStateOf("")
  /** A category's ID, or null for what its rules say. */
  var category by mutableStateOf<String?>(null)
  /** The place picked here, or null for the category's or the usual one. */
  var place by mutableStateOf<SaveLocation?>(null)
  /** Lets a cloud service that loads files from their address itself do so (`ServiceFetchRow`). It stays with the place. */
  var serviceFetches by mutableStateOf(false)
  var isAdding by mutableStateOf(false)
    private set
  /** Why adding didn't work. */
  var problem by mutableStateOf<String?>(null)
  /** The text that was looked at, so that other text is looked at again. */
  var source = ""
    private set
  /** Whether the person typed the one address there is, which may then be in the same network. */
  private var isTyped = false
  /** Goes up with every reset, so that a page that's read for links that are gone isn't kept. */
  private var generation = 0

  val isStarted get() = isInspecting || facts != null
  val count get() = summary?.count ?: 0
  val isSingle get() = count == 1

  /** What the person can take them as. Choosing files by kind is for one page at a time. */
  val choices: List<String> get() = facts?.let { found -> (listOf(found.kind) + found.alternatives).distinct().filter { it != "page" || isSingle } }.orEmpty()

  /** What the links are taken as: "magnet", "torrent", "metalink", "videoPage", "page" or "file". */
  val kind: String? get() = facts?.let { found -> choice?.takeIf { it in choices } ?: found.kind }

  /** Who takes them: "torrents", "media", "webDownloads" or "pageFiles". Several pages go to the media downloader, which looks at each. */
  val handler: String? get() {
    val handler = when (kind ?: return null) {
      "magnet", "torrent" -> "torrents"
      "videoPage" -> "media"
      "page" -> "pageFiles"
      else -> "webDownloads"
    }
    return if (count > 1 && handler == "pageFiles") "media" else handler
  }

  /** The file's size, where its server said it. */
  val size get() = if (isSingle && kind == "file") facts?.size else null
  val pageFiles: List<PageLink> get() = page?.links?.filter { it.kind in pageKinds }.orEmpty()
  /** The site that a sign-in goes to: the first link's, and the page's for its files. */
  val signInHost: String get() = (facts?.url ?: summary?.first)?.toUri()?.host.orEmpty()
  val headerMap: Map<String, String> get() = headers.lines().take(32).mapNotNull { line ->
    val colon = line.indexOf(':')
    if (colon <= 0) return@mapNotNull null
    val name = line.substring(0, colon).trim()
    val value = line.substring(colon + 1).trim()
    if (name.isEmpty() || value.isEmpty()) null else name to value
  }.toMap()
  /** Lines that aren't "Name: value", which are left out. */
  val unreadableHeaders get() = headers.lines().count { line -> line.isNotBlank() && (line.indexOf(':') <= 0 || line.substringAfter(':').isBlank()) }
  /** The kind of the typed checksum, such as "SHA-256", or null while there's none or it can't be read. */
  val checksumKind: String? get() = checksumKind(checksum)
  val isChecksumReadable get() = checksum.isBlank() || checksumKind != null

  val canAdd: Boolean get() = !isInspecting && !isAdding && when (handler) {
    "torrents" -> true
    "webDownloads" -> isChecksumReadable && count > 0
    "pageFiles" -> pageFiles.isNotEmpty()
    else -> false
  }

  /**
   * Looks at what the links in `text` are: magnet links are torrents, a page of a well-known video site goes to the media
   * downloader at once, and otherwise the first link's server is asked. Returns who takes them, or null if there are no links.
   */
  suspend fun start(text: String, typed: Boolean, web: WebStore): String? {
    reset()
    source = text.trim()
    isInspecting = true
    val found = try {
      web.links(text)
    } catch (e: CancellationException) {
      throw e
    } catch (e: Exception) {
      null
    }
    if (found == null || found.count + found.magnets == 0) {
      isInspecting = false
      return null
    }
    summary = found
    isTyped = typed && found.count == 1
    val first = found.first
    if (first == null) {
      isInspecting = false
      return null
    }
    val facts = if (found.count == 0) LinkFacts(kind = "magnet", handler = "torrents", url = first, isConfirmed = true) else try {
      web.inspect(first, isTyped, quick = true)
    } catch (e: CancellationException) {
      throw e
    } catch (e: Exception) {
      LinkFacts(kind = "file", url = first, problem = (e as? EngineException)?.message ?: e.localizedMessage)
    }
    isInspecting = false
    this.facts = facts
    if (facts.kind == "file") facts.name?.let { name = it }
    if (handler == "pageFiles") readPage(web)
    return handler
  }

  /** Takes the links as something else than what was found. */
  suspend fun choose(kind: String, web: WebStore) {
    val found = facts ?: return
    if (kind !in choices) return
    choice = if (kind == found.kind) null else kind
    problem = null
    if (handler == "pageFiles") readPage(web)
  }

  /** Reads which files the page links to, once. */
  private suspend fun readPage(web: WebStore) {
    val url = facts?.url ?: return
    if (page != null || isReadingPage) return
    val shown = generation
    isReadingPage = true
    pageProblem = null
    try {
      val links = web.pageLinks(url, isTyped)
      if (shown != generation) return
      page = links
      // Empty for the words "This page doesn't link to any files".
      if (links.links.isEmpty()) pageProblem = ""
    } catch (e: CancellationException) {
      throw e
    } catch (e: Exception) {
      if (shown == generation) pageProblem = (e as? EngineException)?.message ?: e.localizedMessage.orEmpty()
    } finally {
      if (shown == generation) isReadingPage = false
    }
  }

  /** Forgets the links and what was found about them. The place and the category stay; a sign-in doesn't, since it's for one site. */
  fun reset() {
    generation++
    source = ""
    summary = null
    facts = null
    choice = null
    isInspecting = false
    isTyped = false
    page = null
    isReadingPage = false
    pageProblem = null
    pageKinds = emptySet()
    name = ""
    mirrors = ""
    checksum = ""
    user = ""
    password = ""
    cookies = ""
    headers = ""
    problem = null
  }

  /** Adds the links the way they're taken. True once they're there; otherwise `problem` says why. */
  suspend fun add(app: AppModel, place: SaveLocation?): Boolean {
    val handler = handler ?: return false
    val facts = facts ?: return false
    if (!canAdd) return false
    isAdding = true
    problem = null
    val web = app.swirl.web
    val options = WebOptions(
      place = place, category = category, user = user.trim().ifEmpty { null }, password = password.ifEmpty { null }, cookies = cookies.trim().ifEmpty { null },
      headers = headerMap, serviceFetches = serviceFetches, typed = isTyped)
    return try {
      when {
        // Magnet links go to their sheet, and a torrent file is loaded, the way opening them does.
        handler == "torrents" -> source.split(Regex("\\s+")).filter { "://" in it || it.startsWith("magnet:", true) }.forEach { app.openText(it) }
        kind == "metalink" && isSingle -> web.addMetalink(facts.url, options = options)
        isSingle && handler == "webDownloads" -> web.add(
          listOfNotNull(summary?.first), options.copy(
            name = name.trim().takeIf { it.isNotEmpty() && it != facts.name }, checksum = checksum.trim().ifEmpty { null },
            mirrors = mirrors.lines().map { it.trim() }.filter { it.isNotEmpty() }))
        handler == "webDownloads" -> web.addText(source, options)
        handler == "pageFiles" -> web.addPage(facts.url, pageKinds, options)
        else -> return false
      }
      true
    } catch (e: CancellationException) {
      throw e
    } catch (e: Exception) {
      problem = (e as? EngineException)?.message ?: e.localizedMessage
      false
    } finally {
      isAdding = false
    }
  }

  companion object {
    /** Reads what people paste the way the engine does, for saying at once whether it can be read: hexadecimal or Base64, with its kind in front or not. */
    fun checksumKind(text: String): String? {
      var value = text.trim()
      if (value.isEmpty() || value.length > 400) return null
      val names = mapOf("sha256" to "SHA-256", "sha512" to "SHA-512", "sha384" to "SHA-384", "sha1" to "SHA-1", "sha" to "SHA-1", "md5" to "MD5")
      var named: String? = null
      val mark = value.indexOfFirst { it == ':' || it == '=' }.takeIf { it > 0 } ?: value.indexOf('-').takeIf { it > 0 && value.lowercase().startsWith("sha") }
      if (mark != null) names[value.substring(0, mark).lowercase().filter { it != '-' && it != '_' && it != ' ' }]?.let {
        named = it
        value = value.substring(mark + 1)
      }
      value = value.filter { !it.isWhitespace() }.trim(':')
      val lengths = mapOf(16 to "MD5", 20 to "SHA-1", 32 to "SHA-256", 48 to "SHA-384", 64 to "SHA-512")
      val hex = if (value.length % 2 == 0 && value.isNotEmpty() && value.all { it.isDigit() || it.lowercaseChar() in 'a'..'f' }) value.length / 2 else null
      val base64 = try { Base64.decode(value, Base64.NO_WRAP).size } catch (e: IllegalArgumentException) { null }
      for (bytes in listOfNotNull(hex, base64)) {
        val kind = lengths[bytes] ?: continue
        if (named == null || named == kind) return kind
      }
      return null
    }
  }
}
