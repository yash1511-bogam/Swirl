package app.bitrig.swirl.player

import android.content.Context
import android.net.Uri
import androidx.annotation.OptIn
import androidx.core.net.toUri
import androidx.media3.common.C
import androidx.media3.common.PlaybackException
import androidx.media3.common.util.UnstableApi
import androidx.media3.datasource.BaseDataSource
import androidx.media3.datasource.DataSource
import androidx.media3.datasource.DataSourceException
import androidx.media3.datasource.DataSpec
import androidx.media3.datasource.TransferListener
import app.bitrig.swirl.store.Swirl
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.runBlocking
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.longOrNull
import java.io.IOException
import java.io.InterruptedIOException
import java.util.Base64

/**
 * Streams that the server that's shown opened for this phone (`swirl-stream://<id>/<name>`, Docs/REMOTE.md, "Playing from the server"):
 * the player reads them through the connection, in pieces of at most 1 MB with `stream.read`, from wherever it seeks. A playlist, such as a
 * video that the server still converts, names its parts next to itself, so `swirl-stream://<id>/<part>` reads one of those. Everything
 * else goes on to the player's other ways of reading.
 */
object ServerStreams {
  private const val SCHEME = "swirl-stream"
  /** What one read asks for. The server never gives more. */
  internal const val PIECE = 1 shl 20

  /** The name of each stream itself, by its id, so that a part can be told from the playlist. A player has few open at a time. */
  private val names = object : LinkedHashMap<String, String>(16, 0.75f, true) {
    override fun removeEldestEntry(eldest: MutableMap.MutableEntry<String, String>?): Boolean = size > 32
  }

  fun isStream(address: String) = address.startsWith("$SCHEME://", ignoreCase = true)

  /** Notes an address that the player is given, before it plays it. */
  fun remember(address: String) {
    val uri = address.toUri()
    val id = id(uri) ?: return
    synchronized(names) { names[id] = uri.lastPathSegment.orEmpty() }
  }

  /** The stream's id: 32 hexadecimal digits, as the server makes them, or null for any other address. */
  internal fun id(uri: Uri): String? {
    if (!uri.scheme.equals(SCHEME, ignoreCase = true)) return null
    val id = uri.host?.lowercase() ?: return null
    return id.takeIf { it.length == 32 && it.all { c -> c in '0'..'9' || c in 'a'..'f' } }
  }

  internal fun ownName(id: String): String? = synchronized(names) { names[id] }

  /** Reads streams itself, and gives every other address to [other]. */
  @OptIn(UnstableApi::class)
  class Factory(context: Context, private val other: DataSource.Factory) : DataSource.Factory {
    private val context = context.applicationContext

    override fun createDataSource(): DataSource = Switching(StreamSource(context), other.createDataSource())
  }
}

/** The stream reader for streams, and the other one for everything else, chosen anew for each address. */
@OptIn(UnstableApi::class)
private class Switching(private val streams: DataSource, private val other: DataSource) : DataSource {
  private var current: DataSource? = null

  override fun addTransferListener(transferListener: TransferListener) {
    streams.addTransferListener(transferListener)
    other.addTransferListener(transferListener)
  }

  override fun open(dataSpec: DataSpec): Long {
    val source = if (ServerStreams.id(dataSpec.uri) != null) streams else other
    current = source
    return source.open(dataSpec)
  }

  override fun read(buffer: ByteArray, offset: Int, length: Int): Int = (current ?: throw IOException("Not open")).read(buffer, offset, length)

  override fun getUri(): Uri? = current?.uri

  override fun getResponseHeaders(): Map<String, List<String>> = current?.responseHeaders ?: emptyMap()

  override fun close() {
    val source = current
    current = null
    source?.close()
  }
}

/** One stream of the server, read piece by piece. Whatever the server answers is checked: the piece that was asked for, and no more. */
@OptIn(UnstableApi::class)
private class StreamSource(private val context: Context) : BaseDataSource(true) {
  private class Piece(val data: ByteArray, val size: Long?)

  private var uri: Uri? = null
  private var id = ""
  private var part: String? = null
  /** Where the next byte comes from, and how many more the player wants, or `C.LENGTH_UNSET` when that's not known. */
  private var position = 0L
  private var left = 0L
  private var piece = ByteArray(0)
  private var used = 0
  private var isOpen = false

  override fun open(dataSpec: DataSpec): Long {
    val id = ServerStreams.id(dataSpec.uri) ?: throw IOException("Not a stream of the server")
    uri = dataSpec.uri
    this.id = id
    // The stream itself, or a part that its playlist names next to it. Without a name of its own known, it's the stream.
    val name = dataSpec.uri.lastPathSegment.orEmpty()
    part = ServerStreams.ownName(id)?.takeIf { it != name && name.isNotEmpty() }?.let { name }
    transferInitializing(dataSpec)
    position = dataSpec.position
    val first = fetch(position, ServerStreams.PIECE)
    val size = first.size
    if (size != null && position > size) throw DataSourceException(PlaybackException.ERROR_CODE_IO_READ_POSITION_OUT_OF_RANGE)
    piece = first.data
    used = 0
    left = when {
      dataSpec.length != C.LENGTH_UNSET.toLong() -> dataSpec.length
      size != null -> size - position
      else -> C.LENGTH_UNSET.toLong()
    }
    isOpen = true
    transferStarted(dataSpec)
    return left
  }

  override fun read(buffer: ByteArray, offset: Int, length: Int): Int {
    if (length == 0) return 0
    val isKnown = left != C.LENGTH_UNSET.toLong()
    if (isKnown && left == 0L) return C.RESULT_END_OF_INPUT
    if (used == piece.size) {
      val wanted = if (isKnown) minOf(left, ServerStreams.PIECE.toLong()).toInt() else ServerStreams.PIECE
      val next = fetch(position, wanted)
      if (next.data.isEmpty()) {
        // A file that ends sooner than it said can't give what was promised; the player asks again.
        if (isKnown) throw IOException("The stream ended early")
        return C.RESULT_END_OF_INPUT
      }
      piece = next.data
      used = 0
    }
    var count = minOf(length, piece.size - used)
    if (isKnown) count = minOf(count.toLong(), left).toInt()
    System.arraycopy(piece, used, buffer, offset, count)
    used += count
    position += count
    if (isKnown) left -= count
    bytesTransferred(count)
    return count
  }

  override fun getUri(): Uri? = uri

  override fun close() {
    uri = null
    piece = ByteArray(0)
    used = 0
    if (isOpen) {
      isOpen = false
      transferEnded()
    }
  }

  /** One piece through the connection to the server that's shown. */
  private fun fetch(offset: Long, length: Int): Piece {
    val answer: JsonElement = try {
      runBlocking { Swirl.get(context).call("stream.read", "id" to id, "offset" to offset, "length" to length, "part" to part) }
    } catch (e: InterruptedException) {
      throw InterruptedIOException(e.message)
    } catch (e: CancellationException) {
      throw InterruptedIOException(e.message)
    } catch (e: IOException) {
      throw e
    } catch (e: Exception) {
      throw IOException(e.localizedMessage ?: "stream.read", e)
    }
    val reply = answer as? JsonObject ?: throw IOException("Not a piece of the stream")
    val data = (reply["data"] as? JsonPrimitive)?.contentOrNull?.let { runCatching { Base64.getDecoder().decode(it) }.getOrNull() }
      ?: throw IOException("Not a piece of the stream")
    val at = (reply["offset"] as? JsonPrimitive)?.longOrNull
    // A server that sends another piece than the one asked for, or more of it, isn't believed.
    if (at != offset || data.size > length) throw IOException("Not the piece that was asked for")
    return Piece(data, (reply["size"] as? JsonPrimitive)?.longOrNull?.takeIf { it >= 0 })
  }
}
