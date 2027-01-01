package app.bitrig.swirl.engine.remote

import app.bitrig.swirl.system.attempt
import app.swirl.bridge.SwirlNative
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import java.net.URLDecoder
import javax.crypto.Mac
import javax.crypto.spec.SecretKeySpec

/**
 * What a server's QR code holds (RemoteKit's Pairing.swift): where it is, the SHA-256 of its key, and a secret that works once and
 * for five minutes. It's a link, `swirl://pair?v=1&k=…&s=…&a=192.168.1.5%3A7443&n=Mac%20mini&e=1767225600`, so the phone's camera
 * opens Swirl with it.
 */
data class PairingLink(val server: ByteArray, val secret: ByteArray, val addresses: List<ServerAddress>, val service: String?, val name: String, val expires: Long) {
  override fun equals(other: Any?) = other is PairingLink && server.contentEquals(other.server) && secret.contentEquals(other.secret) && addresses == other.addresses &&
    service == other.service && name == other.name && expires == other.expires

  override fun hashCode() = server.contentHashCode()

  companion object {
    const val MAXIMUM_ADDRESSES = 8

    /** Reads what a camera saw, or what was pasted. Anything else than one of these links gives null, however it was made. */
    fun parse(typed: String): PairingLink? {
      val text = typed.trim()
      if (text.encodeToByteArray().size > 2_048) return null
      val schemeEnd = text.indexOf("://")
      if (schemeEnd < 0 || !text.substring(0, schemeEnd).equals("swirl", true)) return null
      val rest = text.substring(schemeEnd + 3)
      val host = rest.substringBefore('?').substringBefore('#').trimEnd('/')
      if (!host.equals("pair", true) || '?' !in rest) return null
      val query = rest.substringAfter('?').substringBefore('#')
      val items = query.split('&').filter { it.isNotEmpty() }
      if (items.size > 32) return null
      val pairs = items.map { item ->
        val name = item.substringBefore('=')
        val value = if ('=' in item) decode(item.substringAfter('=')) ?: return null else ""
        name to value
      }
      fun value(name: String) = pairs.firstOrNull { it.first == name }?.second
      if (value("v")?.toIntOrNull() != 1) return null
      val server = value("k")?.let(::base64Url)?.takeIf { it.size == 32 } ?: return null
      val secret = value("s")?.let(::base64Url)?.takeIf { it.size == 16 } ?: return null
      // As the Swift side reads it: from 0 to 2^40 seconds, so that the milliseconds below can't overflow.
      val seconds = value("e")?.toLongOrNull()?.takeIf { it in 0L..(1L shl 40) } ?: return null
      val addresses = pairs.filter { it.first == "a" }.mapNotNull { ServerAddress.parse(it.second) }
      val service = value("b")?.let { Text.clean(it, 63) }?.ifEmpty { null }
      if ((addresses.isEmpty() && service == null) || addresses.size > MAXIMUM_ADDRESSES) return null
      return PairingLink(server, secret, addresses, service, Text.clean(value("n").orEmpty(), 64), seconds * 1000)
    }

    /** Percent escapes, strictly: "+" stays a plus, as URLComponents reads it. */
    private fun decode(text: String): String? = runCatching { URLDecoder.decode(text.replace("+", "%2B"), "UTF-8") }.getOrNull()

    /** Base64 for addresses, without "=": what the server writes. */
    internal fun base64Url(text: String): ByteArray? {
      if (text.isEmpty() || text.any { !(it.isLetterOrDigit() && it.code < 128) && it != '-' && it != '_' }) return null
      return runCatching { java.util.Base64.getUrlDecoder().decode(text) }.getOrNull()
    }
  }
}

/** The parts of CPace (draft-irtf-cfrg-cpace) that Kotlin needs itself: lengths in LEB128 in front of each part. */
object LengthValues {
  fun prependLength(data: ByteArray): ByteArray {
    val out = java.io.ByteArrayOutputStream(data.size + 5)
    var length = data.size
    do {
      val low = length and 0x7F
      length = length ushr 7
      out.write(if (length == 0) low else low or 0x80)
    } while (length != 0)
    out.write(data)
    return out.toByteArray()
  }

  fun cat(vararg parts: ByteArray): ByteArray = parts.fold(ByteArray(0)) { all, part -> all + prependLength(part) }
}

/** Pairing, from the device's side (RemotePairing in RemoteKit's RemoteClient.swift). Every function blocks. */
object RemotePairing {
  /** What the device proves with: that it knows the QR code's secret, on this connection, between these two keys. */
  fun proof(secret: ByteArray, client: ByteArray, server: ByteArray, binding: ByteArray): ByteArray {
    val mac = Mac.getInstance("HmacSHA256")
    mac.init(SecretKeySpec(secret, "HmacSHA256"))
    return mac.doFinal(LengthValues.cat("SwirlQR1".encodeToByteArray(), client, server, binding))
  }

  /** The code as it was typed: spaces and dashes are left out, and digits of any script count. Null for anything that isn't eight digits. */
  fun normalize(typed: String): String? {
    val digits = StringBuilder()
    var index = 0
    while (index < typed.length) {
      val point = typed.codePointAt(index)
      index += Character.charCount(point)
      if (Character.isWhitespace(point) || point == '-'.code || point == '–'.code || point == '.'.code) continue
      val value = Character.digit(point, 10)
      if (value !in 0..9) return null
      digits.append(value)
      if (digits.length > 8) return null
    }
    return digits.toString().takeIf { it.length == 8 }
  }

  /** Pairs with the server of a scanned QR code. Its key is checked from the first byte on. */
  fun pair(link: PairingLink, me: DeviceDescription, connector: RemoteConnector, resolve: (String) -> ServerAddress?, now: Long = System.currentTimeMillis()): PairedServer {
    if (link.expires <= now) throw RemoteException(RemoteProblem.expired)
    var last = RemoteException(RemoteProblem.unreachable, link.name)
    val tries: List<() -> ServerAddress?> = link.addresses.map { address -> { address } } + listOfNotNull(link.service?.let { service -> { resolve(service) } })
    for (address in tries) {
      val reached = address() ?: continue
      val opened = try {
        connector.open(reached, link.server, true)
      } catch (e: RemoteException) {
        if (e.problem == RemoteProblem.wrongServer || e.problem == RemoteProblem.needsNewerAndroid) throw e
        last = e
        continue
      }
      try {
        val frames = FrameReader(RemoteProtocol.LIMIT)
        Messages.send(opened, Messages.hello(me, "pair"))
        offers("secret", Messages.receive(opened, frames, RemoteProtocol.GREETING_TIME))
        val binding = opened.binding ?: throw RemoteException(RemoteProblem.needsNewerAndroid)
        val proof = proof(link.secret, opened.ownKey, opened.serverKey, binding)
        Messages.send(opened, Messages.of("pair", "method" to JsonPrimitive("secret"), "proof" to JsonPrimitive(base64(proof))))
        val answer = Messages.receive(opened, frames, RemoteProtocol.PAIRING_STEP_TIME)
        return paired(answer, opened.serverKey, link.addresses, link.service, now)
      } finally {
        leave(opened)
      }
    }
    throw last
  }

  /** Whether pairing by code can run here: CPace's arithmetic is RemoteKit's, in the engine. */
  val canPairByCode get() = SwirlNative.isAvailable

  /**
   * Pairs by the code that the server shows, for when the camera can't be used. The server's key isn't known before, so CPace proves it:
   * only a server that knows the code gets through, and someone in between can test one guess for each try.
   */
  fun pair(code: String, address: ServerAddress, me: DeviceDescription, connector: RemoteConnector, now: Long = System.currentTimeMillis()): PairedServer {
    val digits = normalize(code) ?: throw RemoteException(RemoteProblem.malformedCode)
    if (!canPairByCode) throw RemoteException(RemoteProblem.notOnServer)
    val opened = connector.open(address, null, true)
    var started: String? = null
    try {
      val frames = FrameReader(RemoteProtocol.LIMIT)
      Messages.send(opened, Messages.hello(me, "pair"))
      offers("code", Messages.receive(opened, frames, RemoteProtocol.GREETING_TIME))
      val binding = opened.binding ?: throw RemoteException(RemoteProblem.needsNewerAndroid)
      val start = bridge("pairingCode.start", "code" to digits, "client" to base64(opened.ownKey), "server" to base64(opened.serverKey), "session" to base64(binding))
      started = start.text("id")
      val share = start.text("share") ?: throw RemoteException(RemoteProblem.pairingRefused)
      Messages.send(opened, Messages.of("pair", "method" to JsonPrimitive("code"), "share" to JsonPrimitive(share)))
      val step = Messages.receive(opened, frames, RemoteProtocol.PAIRING_STEP_TIME)
      if (step.text("type") != "pairStep") throw Messages.reason(step)
      val serverShare = step.text("share") ?: throw RemoteException(RemoteProblem.wrongCode)
      val confirmation = step.text("confirm") ?: throw RemoteException(RemoteProblem.wrongCode)
      // Only a server that knew the code can send a proof that passes; nothing more is sent to any other.
      val own = bridge("pairingCode.finish", "id" to started.orEmpty(), "share" to serverShare, "confirm" to confirmation).text("confirm")
        ?: throw RemoteException(RemoteProblem.wrongCode)
      started = null
      Messages.send(opened, Messages.of("pairConfirm", "confirm" to JsonPrimitive(own)))
      val answer = Messages.receive(opened, frames, RemoteProtocol.PAIRING_STEP_TIME)
      return paired(answer, opened.serverKey, listOf(address), null, now)
    } finally {
      try {
        started?.let { id -> attempt { bridge("pairingCode.cancel", "id" to id) } }
      } finally {
        leave(opened)
      }
    }
  }

  private fun offers(method: String, welcome: JsonObject) {
    if (welcome.text("type") != "welcome") throw Messages.reason(welcome)
    if (method !in Welcome.strings(welcome["pairing"], 8)) throw RemoteException(RemoteProblem.pairingRefused)
  }

  private fun paired(message: JsonObject, key: ByteArray, addresses: List<ServerAddress>, service: String?, now: Long): PairedServer {
    if (message.text("type") != "paired") throw Messages.reason(message)
    val device = DeviceSummary.of(message["device"]) ?: throw RemoteException(RemoteProblem.invalidMessage)
    val info = ServerInfo.of(message["server"])
    // The server says which key it has; it has to be the one that TLS saw.
    if (info.id != KeyPin.hex(key)) throw RemoteException(RemoteProblem.wrongServer)
    val welcome = Welcome(1, emptySet(), info, device, Welcome.strings(message["methods"], 512), Welcome.strings(message["topics"], 64), emptySet())
    return PairedServer(KeyPin.hex(key), info.name, info.version, addresses.map { it.toString() }, service, device, paired = now).learn(info, welcome, now)
  }

  private fun leave(link: RemoteLink) {
    attempt { Messages.send(link, Messages.bye("leaving")) }
    link.close()
  }

  private fun base64(bytes: ByteArray): String = java.util.Base64.getEncoder().encodeToString(bytes)

  /** One of the engine's calls for CPace (Engine+RemotePairing.swift), straight to the Swift library: the app's engine may be a server's. */
  private fun bridge(method: String, vararg arguments: Pair<String, String>): JsonObject {
    val answer = Json.parseToJsonElement(SwirlNative.call(method, JsonObject(arguments.associate { (key, value) -> key to JsonPrimitive(value) }).toString())) as? JsonObject
      ?: throw RemoteException(RemoteProblem.pairingRefused)
    (answer["error"] as? JsonObject)?.let { error ->
      throw when (error.text("code")) {
        "wrongCode" -> RemoteException(RemoteProblem.wrongCode)
        "malformedCode" -> RemoteException(RemoteProblem.malformedCode)
        "expired" -> RemoteException(RemoteProblem.expired)
        "busy" -> RemoteException(RemoteProblem.busy)
        else -> RemoteException(RemoteProblem.pairingRefused, serverMessage = error.text("message"))
      }
    }
    return answer["ok"] as? JsonObject ?: JsonObject(emptyMap())
  }
}
