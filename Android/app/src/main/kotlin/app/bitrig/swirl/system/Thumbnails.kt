package app.bitrig.swirl.system

import android.content.Context
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.media.MediaMetadataRetriever
import android.util.LruCache
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.sync.Semaphore
import kotlinx.coroutines.sync.withPermit
import kotlinx.coroutines.withContext
import androidx.core.net.toUri
import java.io.File
import java.net.HttpURLConnection
import java.net.URL
import java.security.MessageDigest

/** Small pictures of videos, from the web or out of a finished file, kept in memory and on disk. */
object Thumbnails {
  private const val WIDTH = 480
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

  private fun fromWeb(context: Context, address: String): Bitmap? = runCatching {
    val name = MessageDigest.getInstance("SHA-256").digest(address.toByteArray()).joinToString("") { "%02x".format(it) }
    val saved = File(File(context.cacheDir, "thumbnails").apply { mkdirs() }, name)
    if (!saved.exists()) {
      val connection = URL(address).openConnection() as HttpURLConnection
      connection.connectTimeout = 10_000
      connection.readTimeout = 10_000
      try {
        val part = File(saved.path + ".part")
        connection.inputStream.use { input -> part.outputStream().use { input.copyTo(it) } }
        part.renameTo(saved)
      } finally {
        connection.disconnect()
      }
    }
    val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
    BitmapFactory.decodeFile(saved.path, bounds)
    BitmapFactory.decodeFile(saved.path, BitmapFactory.Options().apply { inSampleSize = (bounds.outWidth / WIDTH).coerceAtLeast(1) })
  }.getOrNull()

  private fun fromFile(path: String): Bitmap? = runCatching {
    if (!File(path).canRead()) return null
    MediaMetadataRetriever().use { reader ->
      reader.setDataSource(path)
      reader.embeddedPicture?.let { return BitmapFactory.decodeByteArray(it, 0, it.size) }
      reader.getScaledFrameAtTime(5_000_000, MediaMetadataRetriever.OPTION_CLOSEST_SYNC, WIDTH, WIDTH * 9 / 16)
    }
  }.getOrNull()
}
