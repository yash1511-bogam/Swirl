package app.bitrig.swirl.system

import android.content.ClipboardManager
import android.content.Context
import android.util.Patterns
import app.bitrig.swirl.engine.TrafficKind
import java.io.ByteArrayOutputStream
import java.io.IOException
import java.io.InputStream
import java.net.URL
import java.net.URLDecoder

/** The links in some text, and whether there was anything else in it. The same rules as MediaKit's PastedLinks. */
class PastedLinks(text: String) {
  /** In the order they appear, without repeats. */
  val links: List<String>
  val magnets: List<String> = Regex("magnet:\\?\\S+", RegexOption.IGNORE_CASE).findAll(text).map { it.value }.distinct().toList()
  val hasOtherText: Boolean

  init {
    val found = LinkedHashSet<String>()
    val rest = StringBuilder(text)
    val spans = mutableListOf<IntRange>()
    val matcher = Patterns.WEB_URL.matcher(text)
    while (matcher.find()) {
      val before = text.getOrNull(matcher.start() - 1)
      // The end of an email address, or part of a magnet link.
      if (before == '@' || before == ':' || magnets.any { matcher.group() in it }) continue
      val link = matcher.group().trimEnd('.', ',', ')', ';')
      val isWeb = link.startsWith("http://", true) || link.startsWith("https://", true)
      if (!isWeb && "://" in link) continue
      if (!isWeb && '/' !in link && !link.startsWith("www.", true)) continue
      if (found.size < MAXIMUM) found += if (isWeb) link else "https://$link"
      spans += matcher.start() until matcher.end()
    }
    spans.asReversed().forEach { rest.delete(it.first, it.last + 1) }
    links = found.toList()
    hasOtherText = rest.any { it.isLetterOrDigit() }
  }

  companion object {
    const val MAXIMUM = 50
  }
}

object Links {
  /** The name in a magnet link, if it has one. */
  fun name(magnet: String): String? =
    Regex("[?&]dn=([^&]+)").find(magnet)?.groupValues?.get(1)?.let { runCatching { URLDecoder.decode(it, "UTF-8") }.getOrNull() }

  /** Whether it says which torrent it's for. The engine looks more closely. */
  fun isMagnet(text: String) =
    Regex("^magnet:\\?.*xt(\\.\\d+)?=urn:(btih:([a-f0-9]{40}|[a-z2-7]{32})|btmh:1220[a-f0-9]{64}).*", RegexOption.IGNORE_CASE).matches(text.trim())

  /** Android says so on the screen when an app reads the clipboard, so this is only for when someone asks for it. */
  fun clipboard(context: Context): String? =
    context.getSystemService(ClipboardManager::class.java).primaryClip?.takeIf { it.itemCount > 0 }?.getItemAt(0)?.coerceToText(context)?.toString()?.takeIf { it.isNotBlank() }

  fun copy(context: Context, text: String) =
    context.getSystemService(ClipboardManager::class.java).setPrimaryClip(android.content.ClipData.newPlainText("Swirl", text))

  sealed interface Answer {
    class Torrent(val data: ByteArray, val name: String) : Answer
    /** A web page or media file, which may have a video or audio in it. */
    data object Page : Answer
  }

  /** One step of following a link: what's there, or where it leads. */
  private sealed interface Step {
    class Found(val answer: Answer) : Step
    class Moved(val to: URL) : Step
  }

  /** Looks at what's behind a link, the way the route says for looking at links, and waits while that isn't there. */
  suspend fun fetch(context: Context, link: String): Answer {
    var address = URL(link)
    val isOnThisDevice = RoutedHttp.isOnThisDevice(link)
    // Followed here, because Java doesn't go from http to https by itself.
    repeat(8) {
      val here = address
      val step = RoutedHttp.load<Step>(context, TrafficKind.LinkPreviews, here) { connection ->
        connection.connectTimeout = 20_000
        connection.readTimeout = 30_000
        connection.instanceFollowRedirects = false
        connection.setRequestProperty("User-Agent", "Swirl")
        val code = connection.responseCode
        if (code in 300..399) {
          val next = connection.getHeaderField("Location") ?: throw IOException("HTTP $code")
          if (next.startsWith("magnet:", true)) return@load Step.Found(Answer.Torrent(next.toByteArray(), "magnet"))
          return@load Step.Moved(URL(here, next))
        }
        if (code !in 200..299) throw IOException("HTTP $code")
        val type = connection.contentType?.substringBefore(';')?.trim()?.lowercase().orEmpty()
        if (type == "text/html" || type.startsWith("video/") || type.startsWith("audio/")) return@load Step.Found(Answer.Page)
        val data = connection.inputStream.use { it.readUpTo(LARGEST) }
        Step.Found(Answer.Torrent(data, here.path.substringAfterLast('/').ifEmpty { here.host }))
      }
      when (step) {
        is Step.Found -> return step.answer
        is Step.Moved -> {
          // A server out there can't send Swirl on to this device itself.
          if (!isOnThisDevice && RoutedHttp.isOnThisDevice(step.to.toString())) throw IOException("Redirect to this device")
          address = step.to
        }
      }
    }
    throw IOException("Too many redirects")
  }

  /** Torrent files are small. Anything that isn't shouldn't fill the memory. */
  const val LARGEST = 32 * 1024 * 1024
}

/** Everything there is, or an error if it's more than the limit. */
fun InputStream.readUpTo(limit: Int): ByteArray {
  val out = ByteArrayOutputStream()
  val buffer = ByteArray(1 shl 16)
  while (true) {
    val count = read(buffer)
    if (count < 0) return out.toByteArray()
    out.write(buffer, 0, count)
    if (out.size() > limit) throw IOException("The file is too large")
  }
}
