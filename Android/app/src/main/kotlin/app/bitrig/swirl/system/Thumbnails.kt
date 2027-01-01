package app.bitrig.swirl.system

import android.content.Context
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.media.MediaMetadataRetriever
import android.util.LruCache
import app.bitrig.swirl.engine.TrafficKind
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.sync.Semaphore
import kotlinx.coroutines.sync.withPermit
import kotlinx.coroutines.withContext
import androidx.core.net.toUri
import java.io.File
import java.io.InputStream
import java.io.OutputStream
import java.net.URL
import java.security.MessageDigest

/** Small pictures of videos, from the web the way the route says for preview pictures, or out of a finished file, kept in memory and on disk. */
object Thumbnails {
  private const val WIDTH = 480
  private const val TALLEST = 2 * WIDTH
  private const val LARGEST = 16 * 1024 * 1024
  private val memory = object : LruCache<String, Bitmap>(12 * 1024 * 1024) {
    override fun sizeOf(key: String, value: Bitmap) = value.allocationByteCount
  }
  private val few = Semaphore(3)

  fun ready(address: String?, file: String?): Bitmap? = memory.get(address ?: file ?: return null)

  suspend fun load(context: Context, address: String?, file: String?): Bitmap? = withContext(Dispatchers.IO) {
    few.withPermit {
      when {
        address?.startsWith("http") == true -> fromWeb(context, address)
        // One that came from another app has its picture inside.
        address?.startsWith("file:") == true -> address.toUri().path?.let(::fromFile)
        else -> null
      } ?: file?.let(::fromFile)
    }?.also { memory.put(address ?: file, it) }
  }

  private suspend fun fromWeb(context: Context, address: String): Bitmap? = runCatching {
    val name = MessageDigest.getInstance("SHA-256").digest(address.toByteArray()).joinToString("") { "%02x".format(it) }
    val saved = File(File(context.cacheDir, "thumbnails").apply { mkdirs() }, name)
    if (!saved.exists()) {
      val part = File(saved.path + ".part")
      val isWhole = RoutedHttp.load(context, TrafficKind.Thumbnails, URL(address)) { connection ->
        connection.connectTimeout = 10_000
        connection.readTimeout = 10_000
        // A page that says what went wrong is no picture, and isn't kept as one.
        connection.responseCode == 200 && connection.inputStream.use { input -> part.outputStream().use { input.copyUpTo(LARGEST, it) } }
      }
      if (!isWhole) {
        part.delete()
        return null
      }
      part.renameTo(saved)
    }
    val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
    BitmapFactory.decodeFile(saved.path, bounds)
    BitmapFactory.decodeFile(saved.path, BitmapFactory.Options().apply { inSampleSize = shrink(bounds) })
  }.getOrNull()

  private fun InputStream.copyUpTo(limit: Int, output: OutputStream): Boolean {
    val buffer = ByteArray(1 shl 16)
    var total = 0
    while (true) {
      val count = read(buffer)
      if (count < 0) return true
      total += count
      if (total > limit) return false
      output.write(buffer, 0, count)
    }
  }

  private fun shrink(bounds: BitmapFactory.Options) = maxOf(bounds.outWidth / WIDTH, bounds.outHeight / TALLEST).coerceAtLeast(1)

  private fun fromFile(path: String): Bitmap? = runCatching {
    if (!File(path).canRead()) return null
    MediaMetadataRetriever().use { reader ->
      reader.setDataSource(path)
      reader.embeddedPicture?.let { picture ->
        val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
        BitmapFactory.decodeByteArray(picture, 0, picture.size, bounds)
        return BitmapFactory.decodeByteArray(picture, 0, picture.size, BitmapFactory.Options().apply { inSampleSize = shrink(bounds) })
      }
      reader.getScaledFrameAtTime(5_000_000, MediaMetadataRetriever.OPTION_CLOSEST_SYNC, WIDTH, WIDTH * 9 / 16)
    }
  }.getOrNull()
}
