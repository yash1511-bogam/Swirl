package app.bitrig.swirl.system

import android.content.Context
import android.net.Uri
import android.provider.DocumentsContract
import java.io.File
import java.io.IOException
import java.io.InputStream
import java.io.OutputStream
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale
import java.util.UUID

/**
 * Moves backups and other apps' lists between what the person picks with the system's pickers and the cache, where the engine can read and
 * write them by their path. Everything that comes in is a stranger's file, so each copy has a limit for its size, and a folder also for
 * how many files it has and how deep it goes.
 */
object BackupFiles {
  /** Larger than any library of transfers makes, and far from filling a phone. */
  const val LARGEST_BACKUP = 1L shl 30
  /** All of another app's folder together. */
  const val LARGEST_FOLDER = 2L shl 30
  /** One file in it: µTorrent's resume.dat of a large library is a few dozen megabytes. */
  const val LARGEST_FILE = 256L shl 20
  const val MOST_FILES = 50_000
  /** qBittorrent's BT_backup, Transmission's resume and torrents, and Deluge's state are at most two folders down. */
  const val DEEPEST = 4

  /** Something was larger than its limit, or the folder had more than a list of transfers has. */
  class TooLarge : IOException("too large")

  /** Where the engine reads and writes them: a folder of its own in the cache, made afresh for every use. */
  fun place(context: Context, kind: String): File = File(context.cacheDir, "backups/$kind/" + UUID.randomUUID().toString()).apply { mkdirs() }

  /** What a new backup is called, with the day it's made. */
  fun backupName(now: Date = Date()): String = "Swirl Backup " + SimpleDateFormat("yyyy-MM-dd HH.mm", Locale.ROOT).format(now) + ".swirlbackup"

  /** Copies a document that was picked into a file, and stops at `limit` bytes. */
  fun copyIn(context: Context, uri: Uri, into: File, limit: Long = LARGEST_BACKUP): File {
    val stream = context.contentResolver.openInputStream(uri) ?: throw IOException("unreadable")
    stream.use { input -> into.outputStream().use { output -> copy(input, output, limit) } }
    return into
  }

  /** Copies a file the engine wrote into the document the person made with the system's picker. */
  fun copyOut(context: Context, file: File, uri: Uri) {
    val stream = context.contentResolver.openOutputStream(uri, "wt") ?: throw IOException("unwritable")
    stream.use { output -> file.inputStream().use { input -> copy(input, output, Long.MAX_VALUE) } }
  }

  /**
   * Copies another app's folder, picked with the system's picker, into `into`. Nothing in the folder changes.
   * @return How many files were copied.
   */
  fun copyTree(context: Context, tree: Uri, into: File): Int {
    val resolver = context.contentResolver
    var files = 0
    var bytes = 0L
    fun walk(document: String, folder: File, depth: Int) {
      val children = DocumentsContract.buildChildDocumentsUriUsingTree(tree, document)
      val columns = arrayOf(
        DocumentsContract.Document.COLUMN_DOCUMENT_ID, DocumentsContract.Document.COLUMN_DISPLAY_NAME, DocumentsContract.Document.COLUMN_MIME_TYPE,
        DocumentsContract.Document.COLUMN_SIZE)
      val found = mutableListOf<Triple<String, String, Long?>>()
      val folders = mutableListOf<Pair<String, String>>()
      resolver.query(children, columns, null, null, null)?.use { cursor ->
        while (cursor.moveToNext()) {
          val id = cursor.getString(0) ?: continue
          val name = safeName(cursor.getString(1)) ?: continue
          if (cursor.getString(2) == DocumentsContract.Document.MIME_TYPE_DIR) folders += id to name
          else found += Triple(id, name, if (cursor.isNull(3)) null else cursor.getLong(3))
        }
      } ?: throw IOException("unreadable")
      for ((id, name, size) in found) {
        // What's far too large for a list of transfers is the downloads themselves, which aren't needed.
        if (size != null && size > LARGEST_FILE) continue
        files += 1
        if (files > MOST_FILES) throw TooLarge()
        val target = File(folder, name)
        val stream = resolver.openInputStream(DocumentsContract.buildDocumentUriUsingTree(tree, id)) ?: continue
        val copied = stream.use { input -> target.outputStream().use { output -> copy(input, output, minOf(LARGEST_FILE, LARGEST_FOLDER - bytes)) } }
        bytes += copied
      }
      if (depth >= DEEPEST) return
      for ((id, name) in folders) walk(id, File(folder, name).apply { mkdirs() }, depth + 1)
    }
    into.mkdirs()
    walk(DocumentsContract.getTreeDocumentId(tree), into, 1)
    return files
  }

  /** A name from a stranger as one name in a folder: no way up or into another folder. */
  fun safeName(name: String?): String? {
    val cleaned = name?.replace('/', '_')?.replace('\\', '_')?.replace("\u0000", "")?.trim()?.take(200) ?: return null
    return cleaned.takeIf { it.isNotEmpty() && it != "." && it != ".." }
  }

  /** Copies at most `limit` bytes, and fails beyond that rather than keeping a part. */
  fun copy(input: InputStream, output: OutputStream, limit: Long): Long {
    val buffer = ByteArray(64 * 1024)
    var total = 0L
    while (true) {
      val read = input.read(buffer)
      if (read < 0) return total
      total += read
      if (total > limit) throw TooLarge()
      output.write(buffer, 0, read)
    }
  }

  /** Forgets what was copied, once the engine has read it. */
  fun forget(file: File?) {
    val folder = file?.let { if (it.isDirectory) it else it.parentFile } ?: return
    attempt { folder.deleteRecursively() }
  }
}
