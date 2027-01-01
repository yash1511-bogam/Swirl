package app.bitrig.swirl.player

import android.content.Context
import android.net.Uri
import androidx.annotation.OptIn
import androidx.core.net.toUri
import androidx.media3.common.C
import androidx.media3.common.util.UnstableApi
import androidx.media3.datasource.BaseDataSource
import androidx.media3.datasource.DataSource
import androidx.media3.datasource.DataSpec
import androidx.media3.datasource.HttpDataSource
import app.bitrig.swirl.engine.TrafficKind
import app.bitrig.swirl.system.attempt
import app.bitrig.swirl.system.RoutedHttp
import kotlinx.coroutines.runBlocking
import java.io.IOException
import java.io.InputStream
import java.net.URL

/**
 * What the player loads from web addresses, the way the route says for playing from the web: straight there, only on the
 * route's network, through Swirl's relay as its proxy, or not at all. Addresses on this device, such as the engine's servers for
 * streaming, go there as they are. A connection closes as soon as its way isn't the way anymore, and the player then asks again.
 * Files and content of other apps never come here: `DefaultDataSource` reads those itself.
 */
@OptIn(UnstableApi::class)
class RoutedDataSource private constructor(private val context: Context) : BaseDataSource(true) {
  /** Makes one for each load. */
  class Factory(context: Context) : DataSource.Factory {
    private val context = context.applicationContext

    override fun createDataSource(): DataSource = RoutedDataSource(context)
  }

  private var opened: RoutedHttp.Opened? = null
  private var input: InputStream? = null
  private var uri: Uri? = null
  private var headers: Map<String, List<String>> = emptyMap()
  /** What's still to read, or `C.LENGTH_UNSET` when the server didn't say. */
  private var left = 0L
  private var isOpen = false

  override fun open(dataSpec: DataSpec): Long {
    uri = dataSpec.uri
    transferInitializing(dataSpec)
    var address = URL(dataSpec.uri.toString())
    val startsHere = RoutedHttp.isOnThisDevice(address.toString())
    // Followed here, because Java doesn't go from http to https by itself, and each step asks the route again.
    repeat(MOST_REDIRECTS) {
      val next = runBlocking { RoutedHttp.open(context, TrafficKind.Playback, address) }
      opened = next
      val connection = next.connection
      connection.connectTimeout = TIMEOUT
      connection.readTimeout = TIMEOUT
      connection.instanceFollowRedirects = false
      connection.requestMethod = dataSpec.httpMethodString
      for ((name, value) in dataSpec.httpRequestHeaders) connection.setRequestProperty(name, value)
      if (!dataSpec.isFlagSet(DataSpec.FLAG_ALLOW_GZIP)) connection.setRequestProperty("Accept-Encoding", "identity")
      range(dataSpec)?.let { connection.setRequestProperty("Range", it) }
      val body = dataSpec.httpBody
      if (body != null) connection.doOutput = true
      val code = next.signedIn {
        if (body != null) connection.outputStream.use { it.write(body) }
        connection.responseCode
      }
      headers = buildMap<String, List<String>> { connection.headerFields.forEach { (name, values) -> if (name != null) put(name, values) } }
      if (code in 300..399 && dataSpec.httpMethod != DataSpec.HTTP_METHOD_POST) {
        val location = connection.getHeaderField("Location") ?: throw IOException("HTTP $code without a place to go")
        val target = URL(address, location)
        // A server out there can't send the player on to this device itself.
        if (!startsHere && RoutedHttp.isOnThisDevice(target.toString())) throw IOException("Redirect to this device")
        next.close()
        opened = null
        address = target
        uri = target.toString().toUri()
        return@repeat
      }
      return answer(dataSpec, code)
    }
    throw IOException("Too many redirects")
  }

  /** What the server said, made into what the player can read. */
  private fun answer(dataSpec: DataSpec, code: Int): Long {
    val connection = opened?.connection ?: throw IOException("Not open")
    val length = connection.contentLengthLong
    val whole = Regex("bytes \\*/(\\d+)").find(connection.getHeaderField("Content-Range").orEmpty())?.groupValues?.get(1)?.toLongOrNull()
    if (code == 416 && dataSpec.position > 0 && whole == dataSpec.position) {
      // Asked from the very end: nothing is left.
      isOpen = true
      transferStarted(dataSpec)
      left = 0
      return 0
    }
    if (code !in 200..299) throw HttpDataSource.InvalidResponseCodeException(code, connection.responseMessage, null, headers, dataSpec, ByteArray(0))
    val stream = connection.inputStream
    input = stream
    // A server that sends everything from the start has to be read up to where the player asked for.
    val before = if (code == 200) dataSpec.position else 0
    if (before > 0) discard(stream, before)
    left = when {
      dataSpec.length != C.LENGTH_UNSET.toLong() -> dataSpec.length
      length >= 0 -> (length - before).coerceAtLeast(0)
      else -> C.LENGTH_UNSET.toLong()
    }
    isOpen = true
    transferStarted(dataSpec)
    return left
  }

  private fun discard(stream: InputStream, count: Long) {
    var skipped = 0L
    val buffer = ByteArray(64 * 1024)
    while (skipped < count) {
      val read = stream.read(buffer, 0, minOf(buffer.size.toLong(), count - skipped).toInt())
      if (read < 0) throw IOException("The answer ended before the part that was asked for")
      skipped += read
    }
  }

  override fun read(buffer: ByteArray, offset: Int, length: Int): Int {
    if (length == 0) return 0
    if (left == 0L) return C.RESULT_END_OF_INPUT
    val wanted = if (left == C.LENGTH_UNSET.toLong()) length else minOf(length.toLong(), left).toInt()
    val count = (input ?: return C.RESULT_END_OF_INPUT).read(buffer, offset, wanted)
    if (count < 0) return C.RESULT_END_OF_INPUT
    if (left != C.LENGTH_UNSET.toLong()) left -= count
    bytesTransferred(count)
    return count
  }

  override fun getUri(): Uri? = uri

  override fun getResponseHeaders(): Map<String, List<String>> = headers

  override fun close() {
    // Disconnected first, so that closing what's left of the answer doesn't read it to the end.
    opened?.close()
    opened = null
    attempt { input?.close() }
    input = null
    uri = null
    headers = emptyMap()
    if (isOpen) {
      isOpen = false
      transferEnded()
    }
  }

  companion object {
    /** The same as Media3's own: a server that says nothing for this long is retried. */
    private const val TIMEOUT = 8_000
    private const val MOST_REDIRECTS = 8

    /** What the server is asked for, or null for all of it. */
    internal fun range(dataSpec: DataSpec): String? = range(dataSpec.position, dataSpec.length)

    internal fun range(position: Long, length: Long): String? = when {
      position == 0L && length == C.LENGTH_UNSET.toLong() -> null
      length == C.LENGTH_UNSET.toLong() -> "bytes=$position-"
      else -> "bytes=$position-${position + length - 1}"
    }
  }
}
