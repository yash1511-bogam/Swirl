package app.bitrig.swirl.service

import android.Manifest
import android.app.PendingIntent
import android.content.ContentResolver
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.database.ContentObserver
import android.net.Uri
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.provider.DocumentsContract
import android.provider.DocumentsContract.Document
import android.util.Base64
import androidx.core.app.NotificationCompat
import androidx.core.app.NotificationManagerCompat
import androidx.core.content.ContextCompat
import androidx.core.net.toUri
import androidx.lifecycle.DefaultLifecycleObserver
import androidx.lifecycle.LifecycleOwner
import androidx.lifecycle.ProcessLifecycleOwner
import androidx.work.Constraints
import androidx.work.CoroutineWorker
import androidx.work.ExistingPeriodicWorkPolicy
import androidx.work.PeriodicWorkRequestBuilder
import androidx.work.WorkManager
import androidx.work.WorkerParameters
import app.bitrig.swirl.MainActivity
import app.bitrig.swirl.R
import app.bitrig.swirl.engine.EngineClient
import app.bitrig.swirl.engine.WatchAction
import app.bitrig.swirl.engine.WatchEntry
import app.bitrig.swirl.engine.WatchNotice
import app.bitrig.swirl.engine.WatchPlan
import app.bitrig.swirl.engine.WatchState
import app.bitrig.swirl.engine.WatchTaken
import app.bitrig.swirl.engine.WatchedFolder
import app.bitrig.swirl.store.Swirl
import app.bitrig.swirl.system.Folders
import app.bitrig.swirl.system.attempt
import java.io.ByteArrayOutputStream
import java.io.InputStream
import java.util.concurrent.TimeUnit
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableSharedFlow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.drop
import kotlinx.coroutines.flow.filter
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.flow.map
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull

/**
 * Watched folders on Android: folders the person picked with the system's picker, with a permission that lasts. Swirl looks
 * into them at once when it opens or a folder reports a change, every ten seconds while it's on screen, every minute while the
 * engine runs anyway, and about every 15 minutes in the background with WorkManager. WorkManager rather than the transfer
 * service: the service only runs while something moves, always with a notification, and from Android 15 on its kind may only run
 * six hours a day. WorkManager's work needs neither, comes back after a restart, and runs the feeds already.
 *
 * The engine decides everything, the same way as on the Mac, iPhone and iPad: which files count, when one is complete, what was
 * added before, and what happens to a file then (Engine+WatchedFolders.swift). This only lists the folders, reads files whole,
 * and moves, deletes or sets files aside.
 */
object FolderWatch {
  private const val MAX_DEPTH = 8
  private const val MAX_VISITED = 100_000
  private const val MAX_ENTRIES = 10_000
  private const val ROUNDS = 100

  private val current = MutableStateFlow(WatchState())
  /** What each folder did, from the engine. */
  val state: StateFlow<WatchState> = current
  private val looking = Mutex()
  private val wakeUps = MutableSharedFlow<Unit>(extraBufferCapacity = 1)
  /** Swirl's own folders inside each watched one, which listings leave out. */
  private val own = mutableMapOf<String, Set<String>>()
  private val observers = mutableMapOf<String, ContentObserver>()
  private var isStarted = false

  /** Called when the process starts. */
  fun start(context: Context) {
    if (isStarted) return
    isStarted = true
    val app = context.applicationContext
    val swirl = Swirl.get(app)
    swirl.scope.launch {
      // This phone's own folders, also while a server is shown, whose watched folders are on the server.
      swirl.ownSettingsState.map { settings -> settings.watchedFolders.folders.any { it.isEnabled && !it.tree.isNullOrEmpty() } }.distinctUntilChanged()
        .collect { FolderWatchWorker.schedule(app, it) }
    }
    swirl.scope.launch { swirl.ownSettingsState.map { it.watchedFolders }.distinctUntilChanged().drop(1).collect { lookNow(); observe(app, swirl) } }
    swirl.scope.launch { swirl.isRunning.filter { it }.collect { lookNow() } }
    ProcessLifecycleOwner.get().lifecycle.addObserver(object : DefaultLifecycleObserver {
      override fun onStart(owner: LifecycleOwner) {
        observe(app, swirl)
        lookNow()
      }

      override fun onStop(owner: LifecycleOwner) {
        observers.values.forEach(app.contentResolver::unregisterContentObserver)
        observers.clear()
      }
    })
    swirl.scope.launch {
      while (true) {
        // Only while the engine runs anyway; in the background, the worker starts it.
        if (swirl.isRunning.value) lookAtAll(app, swirl)
        withTimeoutOrNull(if (Background.isVisible) 10_000L else 60_000L) { wakeUps.first() }
      }
    }
  }

  /** Looks into every folder soon, such as for the page's button. */
  fun lookNow() {
    wakeUps.tryEmit(Unit)
  }

  /** Providers that say when a folder changes are listened to while Swirl is on screen. */
  private fun observe(context: Context, swirl: Swirl) {
    if (!Background.isVisible) return
    val resolver = context.contentResolver
    val folders = swirl.ownSettings().watchedFolders.folders.filter { it.isEnabled && !it.tree.isNullOrEmpty() }
    observers.keys.filter { id -> folders.none { it.id == id } }.forEach { id -> observers.remove(id)?.let(resolver::unregisterContentObserver) }
    for (folder in folders) {
      if (observers.containsKey(folder.id)) continue
      val tree = Uri.parse(folder.tree)
      val observer = object : ContentObserver(Handler(Looper.getMainLooper())) {
        override fun onChange(selfChange: Boolean) = lookNow()
      }
      attempt {
        resolver.registerContentObserver(DocumentsContract.buildChildDocumentsUriUsingTree(tree, DocumentsContract.getTreeDocumentId(tree)), true, observer)
        observers[folder.id] = observer
      }
    }
  }

  /** Every folder that's on, one after another. */
  suspend fun lookAtAll(context: Context, swirl: Swirl) = looking.withLock {
    var added = 0
    for (folder in swirl.ownSettings().watchedFolders.folders) {
      if (folder.isEnabled && !folder.tree.isNullOrEmpty()) added += look(context, swirl, folder)
    }
    added
  }

  /** One look: lists the folder, hands the engine what's ready, and does what it says with each file. Says how many were added. */
  private suspend fun look(context: Context, swirl: Swirl, folder: WatchedFolder): Int {
    val tree = Uri.parse(folder.tree)
    val resolver = context.contentResolver
    var problem: String? = null
    var added = 0
    try {
      if (resolver.persistedUriPermissions.none { it.uri == tree && it.isReadPermission }) throw NoAccess()
      var rounds = 0
      while (rounds++ < ROUNDS) {
        val listing = withContext(Dispatchers.IO) { list(resolver, tree, folder.includesSubfolders, own[folder.id].orEmpty()) }
        val plan = swirl.call(
          WatchPlan.serializer(), "watch.plan", "folder" to folder.id, "entries" to listing.files.map { it.entry.json() }, "complete" to listing.isComplete)
        own[folder.id] = plan.own.toSet()
        for (entry in plan.read) {
          val found = listing.files.firstOrNull { it.entry.path == entry.path } ?: continue
          val limit = if (entry.path.endsWith(".torrent", ignoreCase = true)) plan.limits.torrent else plan.limits.text
          val read = withContext(Dispatchers.IO) { read(resolver, tree, found, limit) }
          val taken = swirl.call(WatchTaken.serializer(), "watch.take", "folder" to folder.id, "entry" to entry.json(), *read)
          if (taken.added != null) added += 1
          val action = taken.action ?: continue
          val (ok, message) = withContext(Dispatchers.IO) { perform(resolver, tree, found, action) }
          swirl.call(
            "watch.done", "folder" to folder.id, "entry" to entry.json(), "action" to EngineClient.json.encodeToJsonElement(WatchAction.serializer(), action),
            "ok" to ok, "message" to message)
        }
        // More that are ready come in the next round; the others when the engine says they may be read.
        val again = plan.again ?: break
        if (plan.read.isEmpty() || again > System.currentTimeMillis() / 1000.0) break
      }
    } catch (e: CancellationException) {
      throw e
    } catch (_: NoAccess) {
      problem = context.getString(R.string.watch_no_access)
    } catch (e: Exception) {
      problem = e.localizedMessage ?: e.toString()
    }
    attempt { swirl.call("watch.report", "folder" to folder.id, "problem" to problem) }
    // New downloads start the service, where Android allows it.
    if (added > 0) delay(3_000)
    return added
  }

  private class NoAccess : Exception()

  /** A file and where it is, for reading and moving it. */
  private class Found(val entry: WatchEntry, val document: String, val parent: String)

  private class Listing(val files: List<Found>, val isComplete: Boolean)

  private fun WatchEntry.json() = EngineClient.json("path" to path, "size" to size, "modified" to modified)

  /** Everything in the folder that isn't hidden or Swirl's own, by the names the provider gives. */
  private fun list(resolver: ContentResolver, tree: Uri, subfolders: Boolean, own: Set<String>): Listing {
    val files = mutableListOf<Found>()
    var isComplete = true
    var visited = 0
    val projection = arrayOf(Document.COLUMN_DOCUMENT_ID, Document.COLUMN_DISPLAY_NAME, Document.COLUMN_MIME_TYPE, Document.COLUMN_SIZE, Document.COLUMN_LAST_MODIFIED)
    fun walk(parent: String, prefix: String, depth: Int) {
      val cursor = resolver.query(DocumentsContract.buildChildDocumentsUriUsingTree(tree, parent), projection, null, null, null)
      if (cursor == null) {
        // A folder that can't be read isn't an empty one: nothing is forgotten then.
        if (depth == 0) throw NoAccess()
        isComplete = false
        return
      }
      try {
        while (cursor.moveToNext()) {
          visited += 1
          if (visited > MAX_VISITED || files.size >= MAX_ENTRIES) {
            isComplete = false
            return
          }
          val id = cursor.getString(0) ?: continue
          val name = cursor.getString(1) ?: continue
          if (name.isEmpty() || name.startsWith(".") || name.contains('/')) continue
          if (cursor.getString(2) == Document.MIME_TYPE_DIR) {
            if (!subfolders || (depth == 0 && name in own)) continue
            if (depth + 1 >= MAX_DEPTH) {
              isComplete = false
              continue
            }
            walk(id, "$prefix$name/", depth + 1)
          } else {
            val size = if (cursor.isNull(3)) 0L else cursor.getLong(3)
            val modified = if (cursor.isNull(4)) 0.0 else cursor.getLong(4) / 1000.0
            files += Found(WatchEntry("$prefix$name", size, modified), id, parent)
          }
        }
      } finally {
        cursor.close()
      }
    }
    walk(DocumentsContract.getTreeDocumentId(tree), "", 0)
    return Listing(files, isComplete)
  }

  /** The file whole, as long as it's as the listing saw it while it's read, in what `watch.take` wants. */
  private fun read(resolver: ContentResolver, tree: Uri, found: Found, limit: Int): Array<Pair<String, Any?>> {
    val uri = DocumentsContract.buildDocumentUriUsingTree(tree, found.document)
    val seen = found.entry.size to found.entry.modified
    return try {
      if (state(resolver, uri) != seen) return arrayOf<Pair<String, Any?>>("failure" to "changed")
      if (found.entry.size > limit) return arrayOf<Pair<String, Any?>>("failure" to "tooLarge")
      val bytes = resolver.openInputStream(uri)?.use { readUpTo(it, limit + 1) } ?: return arrayOf<Pair<String, Any?>>("failure" to "unreadable", "message" to "")
      when {
        bytes.size > limit -> arrayOf<Pair<String, Any?>>("failure" to "tooLarge")
        bytes.size.toLong() != found.entry.size || state(resolver, uri) != seen -> arrayOf<Pair<String, Any?>>("failure" to "changed")
        else -> arrayOf<Pair<String, Any?>>("base64" to Base64.encodeToString(bytes, Base64.NO_WRAP))
      }
    } catch (e: Exception) {
      arrayOf<Pair<String, Any?>>("failure" to "unreadable", "message" to (e.localizedMessage ?: e.toString()))
    }
  }

  private fun readUpTo(input: InputStream, most: Int): ByteArray {
    val output = ByteArrayOutputStream()
    val buffer = ByteArray(64 shl 10)
    while (output.size() < most) {
      val count = input.read(buffer, 0, minOf(buffer.size, most - output.size()))
      if (count < 0) break
      output.write(buffer, 0, count)
    }
    return output.toByteArray()
  }

  private fun state(resolver: ContentResolver, uri: Uri): Pair<Long, Double>? =
    resolver.query(uri, arrayOf(Document.COLUMN_SIZE, Document.COLUMN_LAST_MODIFIED), null, null, null)?.use {
      if (!it.moveToFirst()) null else (if (it.isNull(0)) 0L else it.getLong(0)) to (if (it.isNull(1)) 0.0 else it.getLong(1) / 1000.0)
    }

  /** Does what the engine said, and says whether it worked, and why not. */
  private fun perform(resolver: ContentResolver, tree: Uri, found: Found, action: WatchAction): Pair<Boolean, String?> = try {
    val uri = DocumentsContract.buildDocumentUriUsingTree(tree, found.document)
    when (action.kind) {
      // Android's folders have no Trash.
      "delete" -> check(DocumentsContract.deleteDocument(resolver, uri))
      "move" -> {
        val target = action.folder?.let { inside(resolver, tree, it) } ?: action.tree?.let {
          val other = it.toUri()
          DocumentsContract.buildDocumentUriUsingTree(other, DocumentsContract.getTreeDocumentId(other))
        } ?: error("No folder to move to.")
        move(resolver, tree, found, target)
      }
      "aside" -> {
        val target = inside(resolver, tree, action.folder ?: "Not Added to Swirl")
        val moved = move(resolver, tree, found, target)
        // The note helps, but the file is out of the way without it too.
        attempt {
          val name = displayName(resolver, moved) ?: found.entry.path.substringAfterLast('/')
          DocumentsContract.createDocument(resolver, target, "text/plain", "$name.txt")?.let { note ->
            resolver.openOutputStream(note)?.use { it.write(action.note.orEmpty().toByteArray()) }
          }
        }
      }
    }
    true to null
  } catch (e: Exception) {
    false to (e.localizedMessage ?: e.toString())
  }

  /** The folder of this name inside the watched one, made when it isn't there. */
  private fun inside(resolver: ContentResolver, tree: Uri, name: String): Uri {
    val root = DocumentsContract.getTreeDocumentId(tree)
    resolver.query(
      DocumentsContract.buildChildDocumentsUriUsingTree(tree, root), arrayOf(Document.COLUMN_DOCUMENT_ID, Document.COLUMN_DISPLAY_NAME, Document.COLUMN_MIME_TYPE),
      null, null, null)?.use { cursor ->
      while (cursor.moveToNext()) {
        if (cursor.getString(1) == name && cursor.getString(2) == Document.MIME_TYPE_DIR) return DocumentsContract.buildDocumentUriUsingTree(tree, cursor.getString(0))
      }
    }
    return DocumentsContract.createDocument(resolver, DocumentsContract.buildDocumentUriUsingTree(tree, root), Document.MIME_TYPE_DIR, name) ?: error("The folder can’t be made.")
  }

  /**
   * Moves a file into a folder. A provider that can't, or a folder of another provider, gets a copy and the original goes. Neither
   * ever replaces a file: moving fails when the name is taken, and a new file gets a name that's free.
   */
  private fun move(resolver: ContentResolver, tree: Uri, found: Found, target: Uri): Uri {
    val source = DocumentsContract.buildDocumentUriUsingTree(tree, found.document)
    val parent = DocumentsContract.buildDocumentUriUsingTree(tree, found.parent)
    runCatching { DocumentsContract.moveDocument(resolver, source, parent, target) }.getOrNull()?.let { return it }
    val name = found.entry.path.substringAfterLast('/')
    val copy = DocumentsContract.createDocument(resolver, target, Folders.type(name), name) ?: error("The file can’t be copied there.")
    try {
      resolver.openInputStream(source)!!.use { input -> resolver.openOutputStream(copy)!!.use { input.copyTo(it) } }
    } catch (e: Exception) {
      attempt { DocumentsContract.deleteDocument(resolver, copy) }
      throw e
    }
    check(DocumentsContract.deleteDocument(resolver, source))
    return copy
  }

  private fun displayName(resolver: ContentResolver, uri: Uri): String? =
    resolver.query(uri, arrayOf(Document.COLUMN_DISPLAY_NAME), null, null, null)?.use { if (it.moveToFirst()) it.getString(0) else null }

  /** The engine's events about watched folders, on its thread. */
  fun receive(context: Context, name: String, text: String) {
    when (name) {
      "watchedFolders" -> runCatching { EngineClient.json.decodeFromString(WatchState.serializer(), text) }.getOrNull()?.let { current.value = it }
      "watch.notify" -> runCatching { EngineClient.json.decodeFromString(WatchNotice.serializer(), text) }.getOrNull()?.let { notify(context, it) }
    }
  }

  private fun notify(context: Context, notice: WatchNotice) {
    if (Build.VERSION.SDK_INT >= 33 && ContextCompat.checkSelfPermission(context, Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED) return
    val open = PendingIntent.getActivity(context, "watch".hashCode(), Intent(context, MainActivity::class.java), PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT)
    val notification = NotificationCompat.Builder(context, Channels.FINISHED_QUIET).setSmallIcon(R.drawable.ic_notification).setColor(context.getColor(R.color.swirl_blue))
      .setContentTitle(notice.title).setContentText(notice.body).setStyle(NotificationCompat.BigTextStyle().bigText(notice.body))
      .setCategory(NotificationCompat.CATEGORY_STATUS).setAutoCancel(true).setContentIntent(open).build()
    NotificationManagerCompat.from(context).notify(("watch" + notice.title).hashCode(), notification)
  }
}

/** Looks into the watched folders while Swirl is closed, about every 15 minutes, which is as often as Android allows. */
class FolderWatchWorker(context: Context, parameters: WorkerParameters) : CoroutineWorker(context, parameters) {
  override suspend fun doWork(): Result {
    Swirl.get(applicationContext).withEngine("folders") { FolderWatch.lookAtAll(applicationContext, this) }
    return Result.success()
  }

  companion object {
    private const val NAME = "folders"

    fun schedule(context: Context, isNeeded: Boolean) {
      val manager = WorkManager.getInstance(context)
      if (!isNeeded) {
        manager.cancelUniqueWork(NAME)
        return
      }
      val request = PeriodicWorkRequestBuilder<FolderWatchWorker>(15, TimeUnit.MINUTES)
        .setConstraints(Constraints.Builder().setRequiresBatteryNotLow(true).build()).build()
      manager.enqueueUniquePeriodicWork(NAME, ExistingPeriodicWorkPolicy.KEEP, request)
    }
  }
}
