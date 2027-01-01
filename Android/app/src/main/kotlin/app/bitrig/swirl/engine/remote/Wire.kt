package app.bitrig.swirl.engine.remote

import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import java.io.IOException
import java.math.BigDecimal
import java.math.BigInteger
import java.nio.ByteBuffer
import java.nio.charset.CharacterCodingException
import java.nio.charset.CodingErrorAction

/** Something on the connection that breaks remote control's rules. It ends the connection, as RemoteKit does. */
class WireException(message: String) : IOException(message)

/**
 * Frames on the encrypted connection, as RemoteKit's Frames.swift makes them: the length of what follows (4 bytes, big-endian,
 * counting the kind and the payload), one byte for the kind, and the payload. A message is kind 1, one UTF-8 JSON object.
 */
object Frames {
  const val MESSAGE = 1

  fun encode(payload: ByteArray, kind: Int = MESSAGE): ByteArray {
    val length = payload.size + 1
    val frame = ByteArray(payload.size + 5)
    frame[0] = (length ushr 24).toByte()
    frame[1] = (length ushr 16).toByte()
    frame[2] = (length ushr 8).toByte()
    frame[3] = length.toByte()
    frame[4] = kind.toByte()
    payload.copyInto(frame, 5)
    return frame
  }

  fun encode(message: JsonObject) = encode(message.toString().encodeToByteArray())
}

/**
 * Takes bytes as they arrive and gives out whole messages. It never keeps more than one frame of at most [limit] bytes and what came
 * with the last read, and it refuses a frame that says it's longer as soon as its length is there, before anything of it is kept.
 * Frames of other kinds are skipped: a later version only sends them after both sides named the capability.
 */
class FrameReader(var limit: Int) {
  private var buffer = ByteArray(0)
  private var start = 0
  private var end = 0

  /** Bytes received but not yet given out. */
  val buffered get() = end - start

  fun append(bytes: ByteArray, count: Int = bytes.size) {
    if (count <= 0) return
    if (end + count > buffer.size) {
      val kept = end - start
      val needed = kept + count
      val next = if (needed <= buffer.size) buffer else ByteArray(maxOf(needed, minOf(buffer.size * 2, needed + (1 shl 16))))
      buffer.copyInto(next, 0, start, end)
      buffer = next
      start = 0
      end = kept
    }
    bytes.copyInto(buffer, end, 0, count)
    end += count
    check()
  }

  /** The next message's payload, or null until all of it is there. */
  fun next(): ByteArray? {
    while (true) {
      val length = check() ?: return null
      if (buffered - 4 < length) return null
      val kind = buffer[start + 4].toInt() and 0xFF
      val payload = buffer.copyOfRange(start + 5, start + 4 + length)
      start += 4 + length
      if (start == end) {
        start = 0
        end = 0
        // A large frame's room isn't kept for the small ones after it.
        if (buffer.size > 1 shl 20) buffer = ByteArray(0)
      }
      if (kind == Frames.MESSAGE) return payload
    }
  }

  /** The length of the first frame once it's known, after checking it. */
  private fun check(): Int? {
    if (buffered < 4) return null
    val length = (buffer[start].toLong() and 0xFF shl 24) or (buffer[start + 1].toLong() and 0xFF shl 16) or
      (buffer[start + 2].toLong() and 0xFF shl 8) or (buffer[start + 3].toLong() and 0xFF)
    if (length == 0L) throw WireException("A frame without its kind")
    if (length - 1 > limit) throw WireException("A frame of ${length - 1} bytes")
    return length.toInt()
  }
}

/**
 * JSON as RemoteKit reads it (RFC 8259, strictly): valid UTF-8, no name twice in an object, nesting at most [depth] deep, numbers
 * of at most 40 characters, and nothing after the value. kotlinx's reader takes the last of two names and doesn't count depth, so
 * everything from a server goes through this one. Whole numbers stay whole.
 */
object StrictJson {
  fun parse(bytes: ByteArray, depth: Int = 32): JsonElement {
    val text = try {
      Charsets.UTF_8.newDecoder().onMalformedInput(CodingErrorAction.REPORT).onUnmappableCharacter(CodingErrorAction.REPORT).decode(ByteBuffer.wrap(bytes)).toString()
    } catch (e: CharacterCodingException) {
      throw WireException("Not UTF-8")
    }
    val reader = Reader(text, depth)
    val value = reader.value(0)
    reader.space()
    if (!reader.isAtEnd) throw WireException("Something after the value")
    return value
  }

  private class Reader(private val text: String, private val depth: Int) {
    private var at = 0
    val isAtEnd get() = at >= text.length

    fun space() {
      while (at < text.length && (text[at] == ' ' || text[at] == '\t' || text[at] == '\n' || text[at] == '\r')) at++
    }

    fun value(level: Int): JsonElement {
      space()
      if (isAtEnd) throw WireException("A value is missing")
      return when (val c = text[at]) {
        '{' -> members(level + 1)
        '[' -> items(level + 1)
        '"' -> JsonPrimitive(string())
        't' -> word("true", JsonPrimitive(true))
        'f' -> word("false", JsonPrimitive(false))
        'n' -> word("null", JsonNull)
        else -> if (c == '-' || c in '0'..'9') number() else throw WireException("Unexpected '$c'")
      }
    }

    private fun word(word: String, value: JsonElement): JsonElement {
      if (!text.startsWith(word, at)) throw WireException("Not $word")
      at += word.length
      return value
    }

    private fun members(level: Int): JsonObject {
      if (level > depth) throw WireException("Nested too deeply")
      at++
      val members = LinkedHashMap<String, JsonElement>()
      space()
      if (at < text.length && text[at] == '}') {
        at++
        return JsonObject(members)
      }
      while (true) {
        space()
        if (isAtEnd || text[at] != '"') throw WireException("A name is missing")
        val name = string()
        space()
        if (isAtEnd || text[at] != ':') throw WireException("':' is missing")
        at++
        if (members.put(name, value(level)) != null) throw WireException("A name twice")
        space()
        if (isAtEnd) throw WireException("An object without its end")
        when (text[at++]) {
          ',' -> continue
          '}' -> return JsonObject(members)
          else -> throw WireException("',' or '}' is missing")
        }
      }
    }

    private fun items(level: Int): JsonArray {
      if (level > depth) throw WireException("Nested too deeply")
      at++
      val items = ArrayList<JsonElement>()
      space()
      if (at < text.length && text[at] == ']') {
        at++
        return JsonArray(items)
      }
      while (true) {
        items += value(level)
        space()
        if (isAtEnd) throw WireException("A list without its end")
        when (text[at++]) {
          ',' -> continue
          ']' -> return JsonArray(items)
          else -> throw WireException("',' or ']' is missing")
        }
      }
    }

    private fun string(): String {
      at++
      val result = StringBuilder()
      while (true) {
        if (isAtEnd) throw WireException("Text without its end")
        val c = text[at++]
        when {
          c == '"' -> return result.toString()
          c == '\\' -> {
            if (isAtEnd) throw WireException("Text without its end")
            when (val escaped = text[at++]) {
              '"', '\\', '/' -> result.append(escaped)
              'b' -> result.append('\b')
              'f' -> result.append('\u000C')
              'n' -> result.append('\n')
              'r' -> result.append('\r')
              't' -> result.append('\t')
              'u' -> {
                val unit = hex()
                if (unit in 0xD800..0xDBFF) {
                  // Half of a pair has to be followed by its other half.
                  if (!text.startsWith("\\u", at)) throw WireException("Half a character")
                  at += 2
                  val low = hex()
                  if (low !in 0xDC00..0xDFFF) throw WireException("Half a character")
                  result.append(unit.toChar()).append(low.toChar())
                } else if (unit in 0xDC00..0xDFFF) {
                  throw WireException("Half a character")
                } else {
                  result.append(unit.toChar())
                }
              }
              else -> throw WireException("Unknown escape")
            }
          }
          c < ' ' -> throw WireException("A control character in text")
          else -> result.append(c)
        }
      }
    }

    private fun hex(): Int {
      if (at + 4 > text.length) throw WireException("A short escape")
      var value = 0
      repeat(4) {
        val digit = Character.digit(text[at++], 16)
        if (digit < 0) throw WireException("Not hexadecimal")
        value = value * 16 + digit
      }
      return value
    }

    private fun number(): JsonPrimitive {
      val begin = at
      if (text[at] == '-') at++
      if (isAtEnd) throw WireException("A number without digits")
      if (text[at] == '0') at++ else digits()
      var isWhole = true
      if (at < text.length && text[at] == '.') {
        at++
        digits()
        isWhole = false
      }
      if (at < text.length && (text[at] == 'e' || text[at] == 'E')) {
        at++
        if (at < text.length && (text[at] == '+' || text[at] == '-')) at++
        digits()
        isWhole = false
      }
      if (at - begin > 40) throw WireException("A number that's too long")
      val literal = text.substring(begin, at)
      return if (isWhole) JsonPrimitive(literal.toLongOrNull() ?: BigInteger(literal)) else JsonPrimitive(BigDecimal(literal))
    }

    private fun digits() {
      val begin = at
      while (at < text.length && text[at] in '0'..'9') at++
      if (at == begin) throw WireException("Digits are missing")
    }
  }
}
