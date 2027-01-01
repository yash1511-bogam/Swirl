package app.bitrig.swirl.engine.demo

import app.bitrig.swirl.engine.*
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.booleanOrNull
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.intOrNull
import kotlinx.serialization.json.jsonPrimitive
import kotlinx.serialization.json.longOrNull
import java.util.UUID
import kotlin.random.Random

/**
 * The `web.` methods of the sample engine, for debug builds, as Engine+Web.swift answers them. A disk image arrives over several
 * connections, an app waits for its turn, a film is done and checked, and a report waits for a sign-in. What's added arrives in a
 * few seconds. Links are told apart by their addresses alone: nothing is sent anywhere.
 */
internal class DemoWeb(private val send: (String, String) -> Unit, private val folder: () -> String) {
  private val json = EngineClient.json
  private var downloads = listOf<WebDownload>()

  fun start(isEmpty: Boolean) {
    if (!isEmpty && downloads.isEmpty()) downloads = samples()
    sendState()
  }

  private fun samples(): List<WebDownload> {
    val now = DemoData.now()
    return listOf(
      WebDownload(
        "demo-web-1", "https://cdimage.debian.org/debian-cd/current/arm64/iso-dvd/debian-13.0.0-arm64-DVD-1.iso", "debian-13.0.0-arm64-DVD-1.iso",
        WebDownload.State.downloading, 3_998_000_000, 2_310_000_000, 38_500_000.0, connections = 6,
        sources = listOf(WebSource("cdimage.debian.org", "inUse", 4, 26_000_000.0, 1_600_000_000), WebSource("ftp.de.debian.org", "inUse", 2, 12_500_000.0, 710_000_000)),
        path = "${folder()}/debian-13.0.0-arm64-DVD-1.iso.part", type = "application/x-iso9660-image", added = now - 600, position = 0,
      ),
      WebDownload(
        "demo-web-2", "https://download.blender.org/release/Blender4.5/blender-4.5.0-macos-arm64.dmg", "blender-4.5.0-macos-arm64.dmg",
        WebDownload.State.queued, 412_000_000, reason = "Waiting for its turn.", added = now - 300, position = 1,
      ),
      WebDownload(
        "demo-web-3", "https://download.blender.org/durian/movies/Sintel.2010.4k.mkv", "Sintel.2010.4k.mkv", WebDownload.State.done,
        4_520_000_000, 4_520_000_000, progress = 1.0, path = "${folder()}/Sintel.2010.4k.mkv", type = "video/x-matroska", check = "matched",
        checkMessage = "The file matches the SHA-256 checksum that’s published next to it.", added = now - 7_200, finished = now - 5_400, position = 2,
      ),
      WebDownload(
        "demo-web-4", "https://example.org/files/report-2025.pdf", "report-2025.pdf", WebDownload.State.failed,
        error = "“example.org” wants a name and password for this file.", asksForSignIn = true, added = now - 120, position = 3,
      ),
    ).map { it.copy(progress = it.progress ?: it.size?.let { size -> it.received.toDouble() / size }) }
  }

  /** A page whose files wait to be chosen, as `web.offerPage` makes it. */
  private var offer: PageOffer? = null

  fun sendState() = send("web", json.encodeToString(WebState.serializer(), WebState(downloads, null, true, offer)))

  /** Once a second: what's downloading gets further, and the next one starts when one is done. */
  fun tick(holding: WaitReason?) {
    if (downloads.isEmpty()) return
    val finished = mutableListOf<WebDownload>()
    downloads = downloads.map { d ->
      if (d.state != WebDownload.State.downloading) return@map d
      if (holding != null) return@map d.copy(state = WebDownload.State.paused, isHeld = true, speed = 0.0, reason = holding.message)
      val size = d.size ?: return@map d
      // Its own limit holds, as the engine's does.
      val speed = minOf(d.speed.takeIf { it > 0 } ?: 24_000_000.0, d.speedLimit?.toDouble() ?: Double.MAX_VALUE)
      val received = minOf(size, d.received + (speed * (0.9 + Random.nextDouble(0.2))).toLong())
      if (received >= size) {
        d.copy(state = WebDownload.State.done, received = size, progress = 1.0, speed = 0.0, timeLeft = null, connections = 0, finished = DemoData.now(),
          path = d.path?.removeSuffix(".part"), check = "nothingToCheck",
          checkMessage = "There was nothing to check this file against, so it could be damaged without anyone knowing.").also { finished += it }
      } else {
        d.copy(received = received, progress = received.toDouble() / size, speed = speed, timeLeft = (size - received) / speed)
      }
    }
    if (holding == null) downloads = downloads.map { if (it.isHeld) it.copy(state = WebDownload.State.queued, isHeld = false, reason = null) else it }
    // One runs at a time here, so the queue shows waiting.
    if (holding == null && downloads.none { it.state == WebDownload.State.downloading }) {
      downloads.firstOrNull { it.state == WebDownload.State.queued }?.let { next ->
        downloads = downloads.map { if (it.id == next.id) it.copy(state = WebDownload.State.downloading, connections = 4, reason = null) else it }
      }
    }
    for (download in finished) send("webCompleted", json.encodeToString(WebDownload.serializer(), download))
    sendState()
  }

  private fun JsonObject.text(key: String) = this[key]?.jsonPrimitive?.contentOrNull.orEmpty()
  private fun JsonObject.texts(key: String) = (this[key] as? JsonArray)?.mapNotNull { it.jsonPrimitive.contentOrNull }.orEmpty()

  /** What the engine would find out about a link, from its address alone. */
  private fun inspect(link: String): LinkFacts {
    val lower = link.lowercase()
    val name = link.substringAfterLast('/').substringBefore('?')
    val ending = name.substringAfterLast('.', "").lowercase()
    val video = listOf("youtube.com", "youtu.be", "vimeo.com", "soundcloud.com", "twitch.tv").any { "/$it" in lower || ".$it" in lower }
    val kind = when {
      lower.startsWith("magnet:") -> "magnet"
      ending == "torrent" -> "torrent"
      ending == "meta4" || ending == "metalink" -> "metalink"
      video -> "videoPage"
      ending.isEmpty() || ending in setOf("html", "htm", "php", "asp", "aspx") -> "page"
      else -> "file"
    }
    val handler = when (kind) {
      "magnet", "torrent" -> "torrents"
      "videoPage" -> "media"
      "page" -> "pageFiles"
      else -> "webDownloads"
    }
    val alternatives = when (kind) {
      "magnet" -> emptyList()
      "page" -> listOf("videoPage", "file")
      "videoPage" -> listOf("page", "file")
      else -> listOf("file")
    }.filter { it != kind }
    return LinkFacts(kind, alternatives, handler, link, name.takeIf { kind == "file" }, size = if (kind == "file") 734_003_200 else null, canContinue = true, isConfirmed = true)
  }

  private fun added(links: List<String>, args: JsonObject): JsonElement {
    val now = DemoData.now()
    val paused = args["paused"]?.jsonPrimitive?.booleanOrNull == true
    val new = links.filter { !it.startsWith("magnet:", true) }.mapIndexed { index, link ->
      val name = args.text("name").takeIf { links.size == 1 && it.isNotBlank() } ?: link.substringAfterLast('/').substringBefore('?').ifEmpty { "download" }
      WebDownload(
        UUID.randomUUID().toString(), link, name, if (paused) WebDownload.State.paused else WebDownload.State.queued, 734_003_200, progress = 0.0,
        path = "${folder()}/$name.part", category = args.text("category").ifEmpty { null }, hasSignIn = args.text("user").isNotEmpty(),
        serviceFetches = args["serviceFetches"]?.jsonPrimitive?.booleanOrNull == true, added = now, position = downloads.size + index,
      )
    }
    downloads = downloads + new
    sendState()
    return json.encodeToJsonElement(AddedDownloads.serializer(), AddedDownloads(new.map { it.id }))
  }

  private fun change(id: String, update: (WebDownload) -> WebDownload): JsonElement {
    downloads = downloads.map { if (it.id == id) update(it) else it }
    sendState()
    return JsonNull
  }

  private val samplePage = PageLinks(
    listOf(
      PageLink("https://example.org/files/handbook.pdf", "handbook.pdf", "The handbook", "document"),
      PageLink("https://example.org/files/samples.zip", "samples.zip", "All samples", "archive"),
      PageLink("https://example.org/files/intro.mp4", "intro.mp4", "Introduction", "video"),
      PageLink("https://example.org/files/release-notes.pdf", "release-notes.pdf", null, "document"),
    ),
    listOf("document", "archive", "video"),
  )

  fun answer(method: String, args: JsonObject): JsonElement {
    val id = args.text("id")
    return when (method) {
      "web.inspect" -> json.encodeToJsonElement(LinkFacts.serializer(), inspect(args.text("url")))
      "web.links" -> {
        // Only "[01-12]" series, which is enough for showing the screens.
        val words = args.text("text").split(Regex("\\s+")).filter { "://" in it || it.startsWith("magnet:") }
        val magnets = words.count { it.startsWith("magnet:") }
        val links = words.filter { !it.startsWith("magnet:") }.flatMap { word ->
          val series = Regex("\\[(\\d+)-(\\d+)]").find(word) ?: return@flatMap listOf(word)
          val (from, to) = series.destructured
          (from.toInt()..to.toInt()).take(10_000).map { word.replaceRange(series.range, it.toString().padStart(from.length, '0')) }
        }
        val names = links.map { it.substringAfterLast('/').substringBefore('?').ifEmpty { it } }
        val shown = if (names.size > 5) names.take(3) else names
        json.encodeToJsonElement(
          LinkSummary.serializer(),
          LinkSummary(links.size, magnets, links.firstOrNull() ?: words.firstOrNull(), shown, if (names.size > 5) names.size - 4 else 0, if (names.size > 5) names.last() else null))
      }
      "web.open" -> {
        val links = args.text("text").split(Regex("\\s+")).filter { "://" in it }.ifEmpty { listOf(args.text("url")) }
        val facts = inspect(links.first())
        if ((args.text("as").ifEmpty { facts.kind }).let { it == "file" || it == "metalink" }) added(links, args) else JsonNull
      }
      "web.add" -> added(args.texts("urls").ifEmpty { args.text("text").split(Regex("\\s+")).filter { "://" in it } }, args)
      "web.addMetalink" -> added(listOf(args.text("url").substringBeforeLast('.') + ".iso"), args)
      "web.pageLinks" -> json.encodeToJsonElement(PageLinks.serializer(), samplePage)
      "web.offerPage" -> {
        offer = PageOffer(args.text("url"), samplePage.links, samplePage.kinds)
        sendState()
        json.encodeToJsonElement(PageOffered.serializer(), PageOffered(true))
      }
      "web.takeOffer" -> {
        val kinds = args.texts("kinds").toSet()
        val links = offer?.links.orEmpty().filter { it.kind in kinds }.map { it.url }
        offer = null
        added(links, args)
      }
      "web.dismissOffer" -> {
        offer = null
        sendState()
        JsonNull
      }
      "web.addMirror" -> JsonNull
      "web.replaceLink" -> {
        val download = downloads.firstOrNull { it.id == id } ?: return JsonNull
        val link = args.text("url")
        // As the engine compares the file, the sample only knows it by its name.
        fun name(address: String) = address.substringBefore('?').substringAfterLast('/')
        if (download.state == WebDownload.State.done) throw EngineException(null, "This download is finished, so its link can’t be replaced.", "finished")
        if (name(link) != name(download.url)) throw EngineException(null, "The new link leads to another file: what it sent differs from what’s already here.", "otherFile")
        change(id) { it.copy(url = link, state = WebDownload.State.queued, error = null, asksForSignIn = false, reason = "Waiting for its turn.") }
      }
      "web.addPage" -> {
        val kinds = args.texts("kinds").toSet()
        val links = mapOf("document" to listOf("https://example.org/files/handbook.pdf", "https://example.org/files/release-notes.pdf"),
          "archive" to listOf("https://example.org/files/samples.zip"), "video" to listOf("https://example.org/files/intro.mp4"))
        added(kinds.flatMap { links[it].orEmpty() }, args)
      }
      "web.pause" -> change(id) { if (it.canPause) it.copy(state = WebDownload.State.paused, speed = 0.0, timeLeft = null, isHeld = false, connections = 0) else it }
      "web.resume", "web.retry" -> change(id) { if (it.canResume) it.copy(state = WebDownload.State.queued, error = null, asksForSignIn = false, reason = "Waiting for its turn.") else it }
      "web.startOver" -> change(id) { it.copy(state = WebDownload.State.queued, received = 0, progress = 0.0, error = null) }
      "web.setSignIn" -> change(id) { if (it.asksForSignIn) it.copy(state = WebDownload.State.queued, hasSignIn = true, error = null, asksForSignIn = false) else it.copy(hasSignIn = true) }
      "web.addChecksum" -> change(id) { if (it.state == WebDownload.State.done) it.copy(check = "matched", checkMessage = "The file matches the SHA-256 checksum you entered.") else it }
      "web.setSpeedLimit" -> {
        val limit = args["limit"]?.jsonPrimitive?.longOrNull?.takeIf { it > 0 }
        // Without one it goes back to its full speed at the next step.
        change(id) { it.copy(speedLimit = limit, speed = if (limit == null) 0.0 else minOf(it.speed, limit.toDouble())) }
      }
      "web.reveal" -> JsonNull
      "web.move" -> {
        val moving = downloads.firstOrNull { it.id == id } ?: return JsonNull
        val rest = downloads.filter { it.id != id }.toMutableList()
        rest.add((args["to"]?.jsonPrimitive?.intOrNull ?: 0).coerceIn(0, rest.size), moving)
        downloads = rest.mapIndexed { index, d -> d.copy(position = index) }
        sendState()
        JsonNull
      }
      "web.remove" -> {
        downloads = downloads.filter { it.id != id }
        sendState()
        JsonNull
      }
      "web.removeFinished" -> {
        downloads = downloads.filter { it.state != WebDownload.State.done }
        sendState()
        JsonNull
      }
      "web.pauseAll" -> {
        downloads = downloads.map { if (it.canPause) it.copy(state = WebDownload.State.paused, speed = 0.0, timeLeft = null, isHeld = false) else it }
        sendState()
        JsonNull
      }
      "web.resumeAll" -> {
        downloads = downloads.map { if (it.canResume) it.copy(state = WebDownload.State.queued, error = null) else it }
        sendState()
        JsonNull
      }
      else -> throw EngineException(null, "The sample engine doesn’t know $method.", "unknownMethod")
    }
  }
}
