package app.bitrig.swirl.engine.remote

import android.content.Context
import app.bitrig.swirl.R
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.longOrNull

/** The fixed parts of remote control's language, as RemoteKit's Protocol.swift has them. Docs/REMOTE.md describes all of it. */
object RemoteProtocol {
  /** The versions this app speaks. A new version only adds to the one before. */
  val versions = listOf(1)
  const val APPLICATION_PROTOCOL = "swirl-remote"
  const val SERVICE_TYPE = "_swirl._tcp"
  const val EXPORTER_LABEL = "EXPORTER-Swirl-Remote"
  const val DEFAULT_PORT = 7_443
  /** What this app can do beyond version 1's minimum: playing through the connection too (ServerStreams.kt). */
  val capabilities = listOf("code", "once", "patch", "stream")

  /** The largest message taken from a server: a state of a thousand torrents is about 1.5 MB. */
  const val LIMIT = 32 shl 20
  const val GREETING_TIME = 10_000L
  const val PAIRING_STEP_TIME = 60_000L
  const val PING_EVERY = 30_000L
  /** A connection that says nothing for this long is gone, even if the system hasn't noticed. */
  const val SILENCE = 75_000L
  /** How long a call waits for a connection, and then for its answer. */
  const val CONNECTION_WAIT = 20_000L
  const val ANSWER_WAIT = 120_000L
}

/** Why something from afar didn't work. The codes are RemoteKit's, which both sides agree on (RemoteError.swift). */
enum class RemoteProblem(val code: String) {
  unreachable("unreachable"), wrongServer("wrongServer"), removed("removed"), version("version"), expired("expired"), used("used"),
  wrongCode("wrongCode"), malformedCode("malformedCode"), invalidInvitation("invalidInvitation"), pairingRefused("pairing"), closed("closed"),
  timedOut("timedOut"), invalidMessage("invalidMessage"), busy("busy"), forbidden("forbidden"), forbiddenFolder("forbiddenFolder"),
  unknownMethod("unknownMethod"), invalidArgument("invalid"), tooLarge("tooLarge"),
  /** The server's TLS turned this device away, which it does once a device was removed there. */
  refusedByServer("refusedByServer"),
  /** Not something this phone can do on a server, such as handing it one of its own files. */
  notOnServer("notOnServer"),
  /** Pairing needs the TLS exporter, which Android has from version 12 on. */
  needsNewerAndroid("needsNewerAndroid"),
  /** What the server's engine said, in the server's words. */
  failed("failed");

  /** Trying again wouldn't help with these. */
  val isFinal get() = this == removed || this == version || this == wrongServer

  companion object {
    fun of(code: String?) = entries.firstOrNull { it.code == code }

    /** The reasons of `bye`, as RemoteError(ByeReason) reads them. */
    fun ofBye(reason: String?) = when (reason) {
      "version" -> version
      "unknown", "removed" -> removed
      "expired" -> expired
      "used" -> used
      "wrongCode" -> wrongCode
      "pairing" -> pairingRefused
      "limits" -> busy
      "invalid" -> invalidMessage
      "timeout" -> timedOut
      else -> closed
    }
  }
}

/** @property serverMessage The words of the server's engine, for problems that aren't RemoteKit's own. */
class RemoteException(val problem: RemoteProblem, val detail: String? = null, val serverMessage: String? = null, val code: String = problem.code) :
  Exception(serverMessage ?: problem.code) {
  /** This device's own words for RemoteKit's problems, in its language, and the server's for the engine's. */
  fun words(context: Context, server: String? = null): String = when (problem) {
    RemoteProblem.unreachable -> context.getString(R.string.remote_unreachable, detail.orEmpty().ifBlank { server.orEmpty() })
    RemoteProblem.wrongServer -> context.getString(R.string.remote_wrong_server)
    RemoteProblem.removed -> context.getString(R.string.remote_removed)
    RemoteProblem.version -> context.getString(R.string.remote_version)
    RemoteProblem.expired -> context.getString(R.string.remote_expired)
    RemoteProblem.used -> context.getString(R.string.remote_used)
    RemoteProblem.wrongCode -> context.getString(R.string.remote_wrong_code)
    RemoteProblem.malformedCode -> context.getString(R.string.remote_malformed_code)
    RemoteProblem.invalidInvitation -> context.getString(R.string.remote_invalid_invitation)
    RemoteProblem.pairingRefused -> context.getString(R.string.remote_pairing_refused)
    RemoteProblem.closed -> context.getString(R.string.remote_closed)
    RemoteProblem.timedOut -> context.getString(R.string.remote_timed_out)
    RemoteProblem.invalidMessage -> context.getString(R.string.remote_invalid_message)
    RemoteProblem.busy -> context.getString(R.string.remote_busy)
    RemoteProblem.forbidden -> context.getString(R.string.remote_forbidden)
    RemoteProblem.forbiddenFolder -> context.getString(R.string.remote_forbidden_folder)
    RemoteProblem.unknownMethod -> context.getString(R.string.remote_unknown_method, detail.orEmpty())
    RemoteProblem.invalidArgument -> context.getString(R.string.remote_invalid_argument, detail.orEmpty())
    RemoteProblem.tooLarge -> context.getString(R.string.remote_too_large)
    RemoteProblem.refusedByServer -> context.getString(R.string.remote_refused_by_server)
    RemoteProblem.notOnServer -> serverMessage ?: context.getString(R.string.remote_not_here, server.orEmpty())
    RemoteProblem.needsNewerAndroid -> context.getString(R.string.remote_needs_android_12)
    RemoteProblem.failed -> serverMessage?.ifBlank { null } ?: context.getString(R.string.remote_closed)
  }

  companion object {
    /** The error of an answer, as RemoteError(answer:) reads it: RemoteKit's codes get this device's words. */
    fun ofAnswer(error: JsonElement?): RemoteException {
      val failure = error as? JsonObject
      val code = failure.text("code")?.take(64) ?: "failed"
      val message = failure.text("message")?.let { Text.clean(it, 1_000) }
      val detail = failure.text("detail")?.let { Text.clean(it, 1_000) }
      val problem = when (code) {
        "busy" -> RemoteProblem.busy
        "forbidden" -> RemoteProblem.forbidden
        "forbiddenFolder" -> RemoteProblem.forbiddenFolder
        "unknownMethod" -> RemoteProblem.unknownMethod
        "invalid" -> RemoteProblem.invalidArgument
        "tooLarge" -> RemoteProblem.tooLarge
        else -> RemoteProblem.failed
      }
      return RemoteException(problem, detail, message, code)
    }
  }
}

/** Where a server can be reached: "host:port", with brackets around an IPv6 address, as RemoteAddress writes it. */
data class ServerAddress(val host: String, val port: Int) {
  override fun toString() = if (':' in host) "[$host]:$port" else "$host:$port"

  companion object {
    /** Also takes what a person types, without a port, or with "swirl://" in front. */
    fun parse(typed: String, defaultPort: Int? = null): ServerAddress? {
      val text = typed.trim().removePrefix("swirl://").trimEnd('/')
      if (text.isEmpty() || text.length > 300 || text.any { it.isWhitespace() || it == '/' || it == '@' }) return null
      val host: String
      val port: Int?
      if (text.startsWith("[")) {
        val close = text.indexOf(']')
        if (close < 0) return null
        host = text.substring(1, close)
        val rest = text.substring(close + 1)
        port = if (rest.isEmpty()) defaultPort else if (rest.startsWith(":")) rest.drop(1).toIntOrNull() else return null
      } else if (text.count { it == ':' } > 1) {
        // An IPv6 address without brackets has no port.
        host = text
        port = defaultPort
      } else {
        host = text.substringBefore(':')
        port = if (':' in text) text.substringAfter(':').toIntOrNull() else defaultPort
      }
      if (host.isEmpty() || port == null || port !in 1..65_535) return null
      return ServerAddress(host, port)
    }
  }
}

/** This device, as the server knows it, with its rights there. */
@Serializable
data class DeviceSummary(val id: String, val name: String = "", val rights: RemoteRight = RemoteRight.look) {
  companion object {
    fun of(value: JsonElement?): DeviceSummary? {
      val members = value as? JsonObject ?: return null
      val id = members.text("id")?.takeIf { it.length in 1..64 } ?: return null
      val rights = RemoteRight.of(members.text("rights")) ?: return null
      return DeviceSummary(id, Text.clean(members.text("name").orEmpty(), 64), rights)
    }
  }
}

/** What a device learns about the server when it connects. `id` is the SHA-256 of its key, in hexadecimal. */
data class ServerInfo(val id: String, val name: String, val version: String, val addresses: List<ServerAddress>) {
  companion object {
    fun of(value: JsonElement?): ServerInfo {
      val members = value as? JsonObject
      val addresses = (members?.get("addresses") as? JsonArray).orEmpty().take(8).mapNotNull { (it as? JsonPrimitive)?.contentOrNull?.let(ServerAddress::parse) }
      return ServerInfo(members.text("id").orEmpty(), Text.clean(members.text("name").orEmpty(), 64), Text.clean(members.text("version").orEmpty(), 64), addresses)
    }
  }
}

/** What a paired device may do there. Each one includes the ones before it (Rights.swift). */
@Serializable
enum class RemoteRight {
  look, add, control, manage;

  companion object {
    fun of(name: String?) = entries.firstOrNull { it.name == name }
  }
}

/**
 * A server as this device keeps it after pairing.
 * @property key The SHA-256 of the server's SubjectPublicKeyInfo in hexadecimal, which every connection checks.
 * @property addresses Where it was reached, newest first.
 * @property service Its name in the home network, for finding it when none of the addresses answer.
 * @property methods The methods this device may call there, from the last welcome.
 */
@Serializable
data class PairedServer(
  val key: String,
  val name: String,
  val version: String = "",
  val addresses: List<String> = emptyList(),
  val service: String? = null,
  val device: DeviceSummary,
  val methods: List<String> = emptyList(),
  val capabilities: List<String> = emptyList(),
  val paired: Long,
  val lastConnected: Long? = null,
) {
  val id get() = key
  val keyBytes get() = KeyPin.fromHex(key)
  val rights get() = device.rights

  /** The server's own addresses first, then where it was found before, as PairedServer.learn does. */
  fun learn(info: ServerInfo, welcome: Welcome?, now: Long): PairedServer {
    val known = (info.addresses.map { it.toString() } + addresses).distinct().take(16)
    return copy(
      name = info.name.ifBlank { name }, version = info.version, addresses = known, device = welcome?.device ?: device,
      methods = welcome?.methods?.sorted() ?: methods, capabilities = welcome?.capabilities?.sorted() ?: capabilities, lastConnected = now,
    )
  }
}

/** What a server says first on a connection of a device it knows. */
data class Welcome(
  val version: Int,
  val capabilities: Set<String>,
  val server: ServerInfo,
  val device: DeviceSummary?,
  val methods: Set<String>,
  val topics: Set<String>,
  val pairing: Set<String>,
) {
  companion object {
    fun of(message: JsonObject) = Welcome(
      (message["version"] as? JsonPrimitive)?.longOrNull?.toInt() ?: 1, strings(message["capabilities"], 32), ServerInfo.of(message["server"]),
      DeviceSummary.of(message["device"]), strings(message["methods"], 512), strings(message["topics"], 64), strings(message["pairing"], 8),
    )

    fun strings(value: JsonElement?, limit: Int): Set<String> =
      (value as? JsonArray).orEmpty().take(limit).mapNotNull { (it as? JsonPrimitive)?.takeIf { primitive -> primitive.isString }?.content }
        .filter { it.encodeToByteArray().size <= 64 }.toSet()
  }
}

/** Text from afar, as RemoteKit's Text.clean: no control or direction characters, which could make one name look like another. */
object Text {
  fun clean(text: String, limit: Int): String {
    val kept = StringBuilder(minOf(text.length, limit * 2))
    var index = 0
    while (index < text.length) {
      val point = text.codePointAt(index)
      index += Character.charCount(point)
      // Joiners are part of some scripts, and of emoji made of several.
      if (point == 0x200C || point == 0x200D) {
        kept.appendCodePoint(point)
        continue
      }
      when (Character.getType(point).toByte()) {
        Character.CONTROL, Character.FORMAT, Character.LINE_SEPARATOR, Character.PARAGRAPH_SEPARATOR, Character.SURROGATE, Character.PRIVATE_USE,
        Character.UNASSIGNED -> Unit
        else -> kept.appendCodePoint(point)
      }
    }
    val trimmed = kept.toString().trim()
    return if (trimmed.codePointCount(0, trimmed.length) > limit) trimmed.substring(0, trimmed.offsetByCodePoints(0, limit)) else trimmed
  }
}

internal fun JsonObject?.text(key: String): String? = (this?.get(key) as? JsonPrimitive)?.takeIf { it.isString }?.content
internal fun JsonObject?.number(key: String): Long? = (this?.get(key) as? JsonPrimitive)?.takeIf { !it.isString }?.longOrNull
