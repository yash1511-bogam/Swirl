package app.bitrig.swirl.system

import android.content.ActivityNotFoundException
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.os.Environment
import android.os.StatFs
import android.os.storage.StorageManager
import android.provider.DocumentsContract
import android.provider.Settings
import android.webkit.MimeTypeMap
import androidx.core.content.FileProvider
import java.io.File
import java.io.FileOutputStream

/**
 * Where downloads go. The engine needs real paths, and Android lets every app make files with paths in the
 * shared Download and Documents folders, where other apps and a computer can see them. Anywhere else, only in the app's own
 * folders, such as on an SD card.
 */
object Folders {
  private const val DOCUMENTS = "com.android.externalstorage.documents"

  /** Download/Swirl, or the app's own folder when that can't be used. */
  fun usual(context: Context): File {
    val shared = File(Environment.getExternalStorageDirectory(), "${Environment.DIRECTORY_DOWNLOADS}/Swirl")
    return if (canWrite(shared)) shared else context.getExternalFilesDir(Environment.DIRECTORY_DOWNLOADS) ?: File(context.filesDir, "Downloads")
  }

  /** The app's folders on SD cards and USB drives. */
  fun removable(context: Context): List<File> = context.getExternalFilesDirs(null).drop(1).filterNotNull().map { File(it, "Swirl") }

  /** Finds out by really making a file. */
  fun canWrite(folder: File): Boolean = runCatching {
    folder.mkdirs()
    val probe = File(folder, ".swirl-${System.nanoTime()}")
    probe.createNewFile() && probe.delete()
  }.getOrDefault(false)

  /** The path of a folder that was picked with Android's own picker, if it's in storage that has paths. */
  fun path(tree: Uri): File? {
    if (tree.authority != DOCUMENTS) return null
    val id = DocumentsContract.getTreeDocumentId(tree)
    val volume = id.substringBefore(':')
    val path = id.substringAfter(':', "")
    val root = if (volume == "primary") Environment.getExternalStorageDirectory() else File("/storage/$volume")
    return if (volume == "home") File(Environment.getExternalStorageDirectory(), "Documents/$path") else File(root, path)
  }

  /** "Download › Swirl", or the drive's name for its own folder. */
  fun title(context: Context, path: String): String {
    val file = File(path)
    val shared = Environment.getExternalStorageDirectory().path
    if (path.startsWith("$shared/Android/data")) return "Swirl"
    if (path.startsWith("$shared/")) return path.removePrefix("$shared/").trim('/').replace("/", " › ")
    val volume = runCatching { context.getSystemService(StorageManager::class.java).getStorageVolume(file) }.getOrNull()
    return volume?.takeIf { !it.isPrimary }?.getDescription(context) ?: file.name
  }

  data class Space(val name: String, val free: Long, val total: Long)

  fun space(context: Context, path: String): Space? = runCatching {
    val file = generateSequence(File(path)) { it.parentFile }.first { it.exists() }
    val stats = StatFs(file.path)
    val volume = context.getSystemService(StorageManager::class.java).getStorageVolume(file)
    Space(volume?.getDescription(context) ?: android.os.Build.MODEL, stats.availableBytes, stats.totalBytes)
  }.getOrNull()

  fun type(name: String): String =
    MimeTypeMap.getSingleton().getMimeTypeFromExtension(name.substringAfterLast('.', "").lowercase()) ?: "application/octet-stream"

  private fun uri(context: Context, file: File): Uri = FileProvider.getUriForFile(context, "${context.packageName}.files", file)

  fun open(context: Context, file: File): Boolean = start(
    context, Intent(Intent.ACTION_VIEW).setDataAndType(uri(context, file), type(file.name)).addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION))

  fun openWith(context: Context, file: File): Boolean = start(
    context, Intent.createChooser(
      Intent(Intent.ACTION_VIEW).setDataAndType(uri(context, file), type(file.name)).addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION), file.name))

  fun shareIntent(context: Context, files: List<File>): Intent {
    val uris = ArrayList(files.map { uri(context, it) })
    val send = if (uris.size == 1) Intent(Intent.ACTION_SEND).putExtra(Intent.EXTRA_STREAM, uris[0]) else Intent(Intent.ACTION_SEND_MULTIPLE).putParcelableArrayListExtra(Intent.EXTRA_STREAM, uris)
    val types = files.map { type(it.name) }.distinct()
    send.type = types.singleOrNull() ?: "*/*"
    // The clip is what gives the other app permission to read them.
    send.clipData = android.content.ClipData.newRawUri(null, uris[0]).apply { uris.drop(1).forEach { addItem(android.content.ClipData.Item(it)) } }
    return Intent.createChooser(send.addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION), null)
  }

  fun share(context: Context, files: List<File>): Boolean = files.isNotEmpty() && start(context, shareIntent(context, files))

  fun shareText(context: Context, text: String): Boolean = start(context, Intent.createChooser(Intent(Intent.ACTION_SEND).setType("text/plain").putExtra(Intent.EXTRA_TEXT, text), null))

  /** Shows a folder in the phone's Files app. */
  fun show(context: Context, folder: File): Boolean {
    val shared = Environment.getExternalStorageDirectory().path
    val id = when {
      folder.path.startsWith(shared) -> "primary:" + folder.path.removePrefix(shared).trim('/')
      folder.path.startsWith("/storage/") -> folder.path.removePrefix("/storage/").replaceFirst('/', ':')
      else -> return false
    }
    val view = Intent(Intent.ACTION_VIEW).setDataAndType(DocumentsContract.buildDocumentUri(DOCUMENTS, id), DocumentsContract.Document.MIME_TYPE_DIR)
    // Without a permission to go with it: this app has none for a folder of the Files app, and Android then refuses the whole thing.
    return start(context, view) || start(context, Intent("android.intent.action.VIEW_DOWNLOADS"))
  }

  /** Sticks, disks and cards that are connected right now. Of some, Android only says that they're there, and then their size is 0. */
  fun drives(context: Context): List<Space> = context.getSystemService(StorageManager::class.java).storageVolumes
    .filter { !it.isPrimary && (it.state == Environment.MEDIA_MOUNTED || it.state == Environment.MEDIA_MOUNTED_READ_ONLY) }
    .map { volume ->
      val root = if (Build.VERSION.SDK_INT >= 30) volume.directory else context.getExternalFilesDirs(null).firstOrNull { folder -> volume.uuid?.let { folder?.path?.contains("/$it/") } == true }
      val stats = runCatching { root?.let { StatFs(it.path) } }.getOrNull()
      Space(volume.getDescription(context), stats?.availableBytes ?: 0, stats?.totalBytes ?: 0)
    }

  /** The phone's own page about its storage: what takes how much, and what can go. Not every phone has the same one. */
  fun openStorage(context: Context) =
    listOf(Settings.ACTION_INTERNAL_STORAGE_SETTINGS, Settings.ACTION_MEMORY_CARD_SETTINGS, Settings.ACTION_SETTINGS).any { start(context, Intent(it)) }

  fun start(context: Context, intent: Intent): Boolean = try {
    context.startActivity(intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
    true
  } catch (_: ActivityNotFoundException) {
    false
  } catch (_: SecurityException) {
    false
  }

  /** Copies something that only has an address, such as a picked file, to a place with a path. */
  fun copy(context: Context, from: Uri, to: File, progress: (Long) -> Unit = {}) {
    to.parentFile?.mkdirs()
    context.contentResolver.openInputStream(from)!!.use { input ->
      FileOutputStream(to).use { output ->
        val buffer = ByteArray(1 shl 18)
        var total = 0L
        while (true) {
          val count = input.read(buffer)
          if (count < 0) break
          output.write(buffer, 0, count)
          total += count
          progress(total)
        }
      }
    }
  }
}
