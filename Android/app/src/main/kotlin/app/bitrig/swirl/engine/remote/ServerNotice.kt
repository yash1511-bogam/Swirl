package app.bitrig.swirl.engine.remote

import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.intOrNull

/**
 * Something that finished or stopped on a paired server that isn't shown, for this phone's notifications while Swirl runs, as Apple's
 * ServerNotice (App/Model/ServerMirror.swift). Only the server's own one-time events say it, and only names and the server's words are in
 * them. The server that's shown tells of it with the events the screens get.
 */
data class ServerNotice(
  val kind: Kind,
  /** The paired server's ID, which touching the notification shows. */
  val server: String,
  val serverName: String,
  /** The transfer, video or web download there, or empty for uploads. */
  val id: String,
  /** Its name, or for uploads the one file that arrived. */
  val title: String,
  /** How many files arrived in the cloud, for uploads. */
  val count: Int = 0,
  /** Why it stopped, in the server's words. */
  val reason: String = "",
  /** Video, audio or a web download, which the Downloads page shows, rather than a transfer. */
  val isMedia: Boolean = false,
) {
  enum class Kind { finished, failed, uploaded }

  companion object {
    /** All that's watched of the servers that aren't shown: what finishes or stops there, and uploads that arrived. */
    val TOPICS = listOf("completed", "failed", "mediaCompleted", "mediaFailed", "webCompleted", "webFailed", "uploadsFinished")

    /** Null for any other event, and for one without a name, which would say nothing. */
    fun read(topic: String, value: JsonElement, server: PairedServer): ServerNotice? {
      val item = value as? JsonObject ?: return null
      fun text(key: String, limit: Int) = (item[key] as? JsonPrimitive)?.takeIf { it.isString }?.contentOrNull?.let { clean(it, limit) }.orEmpty()
      val id = text("id", 128)
      val (kind, title, isMedia) = when (topic) {
        "completed" -> Triple(Kind.finished, text("name", 200), false)
        "mediaCompleted" -> Triple(Kind.finished, text("title", 200), true)
        "webCompleted" -> Triple(Kind.finished, text("name", 200), true)
        "failed" -> Triple(Kind.failed, text("name", 200), false)
        "mediaFailed", "webFailed" -> Triple(Kind.failed, text("name", 200), true)
        "uploadsFinished" -> Triple(Kind.uploaded, text("name", 200), false)
        else -> return null
      }
      // A count that makes no sense counts as one, as on the other devices.
      val count = if (kind == Kind.uploaded) (item["count"] as? JsonPrimitive)?.takeUnless { it.isString }?.intOrNull?.takeIf { it in 1..1_000_000 } ?: 1 else 0
      if (title.isEmpty() && !(kind == Kind.uploaded && count > 1)) return null
      val name = clean(server.name, 200).ifEmpty { "Swirl" }
      return ServerNotice(kind, server.id, name, if (kind == Kind.uploaded) "" else id, title, count, if (kind == Kind.failed) text("message", 500) else "", isMedia)
    }

    /** One line, without what a server could use to make it look like something else. */
    private fun clean(text: String, limit: Int) = text.filter { !it.isISOControl() && it != '\u2028' && it != '\u2029' }.trim().take(limit)
  }
}
