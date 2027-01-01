package app.bitrig.swirl.ui.backup

import android.app.Application
import android.content.Context
import android.net.Uri
import android.provider.DocumentsContract
import androidx.annotation.StringRes
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.lifecycle.AndroidViewModel
import androidx.lifecycle.viewModelScope
import app.bitrig.swirl.R
import app.bitrig.swirl.engine.BackupCopy
import app.bitrig.swirl.engine.BackupPreview
import app.bitrig.swirl.engine.EngineException
import app.bitrig.swirl.engine.FolderMapping
import app.bitrig.swirl.engine.ImportPreviewItem
import app.bitrig.swirl.engine.ImportScan
import app.bitrig.swirl.engine.RestoreReport
import app.bitrig.swirl.engine.TransferCategory
import app.bitrig.swirl.store.ImportChoices
import app.bitrig.swirl.store.Swirl
import app.bitrig.swirl.system.BackupFiles
import app.bitrig.swirl.system.Format
import app.bitrig.swirl.system.Languages
import app.bitrig.swirl.system.attempt
import java.io.File
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableSharedFlow
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

// Backups, restoring, moving in from other apps, moving out and repairing: what the Backup & Moving page chooses and does.

/** A restore while it's being chosen. Nothing changes until it's run. */
data class RestoreDraft(
  val file: File,
  /** One of the automatic copies, which stays where it is afterwards. */
  val isCopy: Boolean = false,
  /** A backup on the server that's shown, which stays there: `file` is its path there, and nothing of it is on this phone. */
  val isOnServer: Boolean = false,
  /** One of the server's automatic copies, which it opens by its name. */
  val copyName: String? = null,
  /** The server that was shown when it was opened, whose token it has. */
  val shownAt: String? = null,
  val preview: BackupPreview? = null,
  /** The backup has a password, which has to be typed before it can be read. */
  val needsPassword: Boolean = false,
  val isWrongPassword: Boolean = false,
  val transfers: Boolean = true,
  val settings: Boolean = true,
  val feeds: Boolean = true,
  val connections: Boolean = true,
  /** The other device's folders, and where they are here. */
  val folders: Map<String, String> = emptyMap(),
  /** For what's in no folder that's mapped, and isn't here. */
  val fallback: String? = null,
  /** The backup's cloud connections, and the ones here they become, or "" to save on this device instead. */
  val accounts: Map<String, String> = emptyMap(),
  val replaces: Boolean = false,
  val checksFully: Boolean = false,
  val isWorking: Boolean = false,
)

/** What was opened, with the folders Swirl found, and connections that aren't here saved on this device until another is chosen. */
fun RestoreDraft.opened(preview: BackupPreview): RestoreDraft = copy(
  preview = preview, needsPassword = false, isWrongPassword = false, folders = preview.suggestions.associate { it.from to it.to },
  accounts = preview.accounts.filter { !it.isHere }.associate { it.id to "" }, settings = preview.hasSettings,
  feeds = preview.feedCount > 0 || preview.ruleCount > 0, connections = preview.connections.isNotEmpty())

/** The folders that are mapped to one here. */
fun RestoreDraft.mappings(): List<FolderMapping> =
  preview?.folders.orEmpty().mapNotNull { from -> folders[from]?.takeIf { it.isNotEmpty() }?.let { FolderMapping(from, it) } }

/** What becomes of each connection: the same one here needs nothing, nor one that comes along with its keys. */
fun RestoreDraft.accountChoices(): Map<String, String> = preview?.accounts.orEmpty()
  .filter { !it.isHere && !(it.comesAlong && connections) }.associate { it.id to (accounts[it.id] ?: "") }

/** Another app's transfers while they're being looked at. */
data class MoveInDraft(
  /** The copy of the other app's folder in the cache, until it was read. */
  val folder: File?,
  /** The other app's folder on the server that's shown, which the server reads where it is. */
  val serverFolder: String? = null,
  /** The server that was shown when it was read, whose token it has. */
  val shownAt: String? = null,
  /** Swirl couldn't tell which app it's from, so the person says. */
  val needsClient: Boolean = false,
  val scan: ImportScan? = null,
  val items: List<ImportPreviewItem>? = null,
  val folders: Map<String, String> = emptyMap(),
  val fallback: String? = null,
  /** The other app's categories by name: `NEW_CATEGORY`, "" for none, or a Swirl category's ID. */
  val categories: Map<String, String> = emptyMap(),
  val asLabels: Boolean = false,
  val keepsStates: Boolean = false,
  val checksFully: Boolean = false,
  val isWorking: Boolean = false,
)

/** Makes a Swirl category of the same name. */
const val NEW_CATEGORY = "new"

/** What a scan found, with the folders Swirl suggests, and categories that become Swirl's of the same name. */
fun MoveInDraft.scanned(scan: ImportScan, existing: List<TransferCategory>): MoveInDraft = copy(
  folder = null, needsClient = false, scan = scan, folders = scan.suggestions.associate { it.from to it.to },
  categories = scan.categories.associate { other -> other.name to (existing.firstOrNull { it.name.equals(other.name, ignoreCase = true) }?.id ?: NEW_CATEGORY) })

/** @param made Swirl's categories that were just made for the other app's, by their names. */
fun MoveInDraft.choices(made: Map<String, String> = emptyMap()): ImportChoices = ImportChoices(
  folders = scan?.folders.orEmpty().mapNotNull { from -> folders[from]?.takeIf { it.isNotEmpty() }?.let { FolderMapping(from, it) } }, fallbackFolder = fallback,
  categories = categories.mapNotNull { (name, id) -> (made[name] ?: id.takeIf { it.isNotEmpty() && it != NEW_CATEGORY })?.let { name to it } }.toMap(),
  categoriesBecomeLabels = asLabels, keepsStates = keepsStates, check = if (checksFully) "full" else "quick")

/** What came of something, said in an alert. */
data class Outcome(val title: String, val lines: List<String> = emptyList(), val isProblem: Boolean = false, val offersRestart: Boolean = false, val folder: String? = null)

/** Does the work of the page in the background, so that it goes on while the page is folded, turned or moved beside the list. */
class BackupModel(application: Application) : AndroidViewModel(application) {
  private val swirl = Swirl.get(application)
  private val store get() = swirl.backups
  private val context: Context get() = Languages.wrap(getApplication())

  var restore by mutableStateOf<RestoreDraft?>(null)
    private set
  var moveIn by mutableStateOf<MoveInDraft?>(null)
    private set
  /** The app copies what was picked into the cache, before the engine can read it. */
  var isCopying by mutableStateOf(false)
    private set
  var outcome by mutableStateOf<Outcome?>(null)
  /** Whether the library can be read, once that was asked. */
  var isHealthy by mutableStateOf<Boolean?>(null)
    private set
  /** What just ended, to be felt: true for done, false for a failure. */
  val felt = MutableSharedFlow<Boolean>(extraBufferCapacity = 4)
  private var previewing: Job? = null

  init {
    // What was copied in before Android closed the app, which nothing could forget then, up to a backup's or another app's whole size.
    // Only what's there now: what this page copies in from now on goes once it's done with.
    val leftovers = if (store.state.value.work != null) emptyList<File>() else File(application.cacheDir, "backups").listFiles().orEmpty().flatMap { it.listFiles().orEmpty().toList() }
    if (leftovers.isNotEmpty()) swirl.stores.scope.launch(Dispatchers.IO) { leftovers.forEach { attempt { it.deleteRecursively() } } }
  }

  private fun words(@StringRes id: Int, vararg values: Any) = context.getString(id, *values)

  private fun problem(@StringRes title: Int, error: Exception): Outcome {
    felt.tryEmit(false)
    val message = when (error) {
      is BackupFiles.TooLarge -> words(R.string.too_large_backup)
      else -> error.localizedMessage ?: error.toString()
    }
    return Outcome((error as? EngineException)?.title ?: words(title), listOf(message), isProblem = true)
  }

  /** Runs the work, and says what went wrong under `title`. */
  private fun work(@StringRes title: Int, block: suspend () -> Unit) = viewModelScope.launch {
    try {
      block()
    } catch (e: CancellationException) {
      throw e
    } catch (e: Exception) {
      outcome = problem(title, e)
    }
  }

  // Backing up

  /** Writes a backup into the document the person made, with the password if there is one. */
  fun backUp(target: Uri, password: String?) = work(R.string.couldnt_back_up) {
    val folder = BackupFiles.place(context, "out")
    try {
      val file = File(folder, BackupFiles.backupName())
      val summary = store.create(file.path, password?.ifEmpty { null })
      withContext(Dispatchers.IO) { BackupFiles.copyOut(context, File(summary.path.ifEmpty { file.path }), target) }
      felt.tryEmit(true)
      outcome = Outcome(
        words(R.string.backup_saved),
        listOf(words(R.string.category_count, summary.transfers), Format.bytes(summary.bytes), words(if (summary.isEncrypted) R.string.backup_with_secrets else R.string.backup_without_secrets)))
    } catch (e: Exception) {
      // An empty document would look like a backup.
      withContext(Dispatchers.IO) { attempt { DocumentsContract.deleteDocument(context.contentResolver, target) } }
      throw e
    } finally {
      withContext(Dispatchers.IO) { BackupFiles.forget(folder) }
    }
  }

  /** Puts an automatic copy where the person wants it, such as on a computer or in the cloud. */
  fun saveCopy(copy: BackupCopy, target: Uri) = work(R.string.couldnt_back_up) {
    withContext(Dispatchers.IO) { BackupFiles.copyOut(context, File(copy.path), target) }
    felt.tryEmit(true)
  }

  fun makeCopy() = work(R.string.couldnt_back_up) {
    store.makeCopy()
    felt.tryEmit(true)
  }

  fun setPassword(password: String?) = work(R.string.couldnt_back_up) { store.setPassword(password?.ifEmpty { null }) }

  // A server's backups

  /** The server that's shown, or null for this phone. */
  private val shown: String? get() = swirl.remote.chosen.value

  /** A backup on the server, into a file at `path` there, always with a password. It stays there: nothing of it comes through the connection. */
  fun backUpThere(path: String, password: String) = work(R.string.couldnt_back_up) {
    val summary = store.create(path, password)
    felt.tryEmit(true)
    val server = swirl.remote.chosenServer?.name.orEmpty()
    outcome = Outcome(
      words(R.string.backup_saved), listOf(words(R.string.remote_backup_saved_there, server), summary.path.ifEmpty { path }, words(R.string.category_count, summary.transfers), Format.bytes(summary.bytes)))
  }

  /** A backup in a file on the server, which the server reads where it is. */
  fun openThere(path: String) = work(R.string.couldnt_open_backup) { read(RestoreDraft(File(path), isOnServer = true, shownAt = shown), null) }

  /** Another app's folder on the server, which the server reads where it is. Nothing in it changes. */
  fun moveInThere(path: String, categories: List<TransferCategory>) = work(R.string.couldnt_move_in) {
    val draft = MoveInDraft(null, serverFolder = path, shownAt = shown)
    moveIn = draft.copy(isWorking = true)
    val client = try {
      store.detect(path)
    } catch (e: Exception) {
      cancelMoveIn()
      throw e
    }
    if (client == null) moveIn = draft.copy(needsClient = true) else scan(draft, client, categories)
  }

  // Restoring

  /** Copies the picked backup into the cache, and reads it. */
  fun open(document: Uri) = work(R.string.couldnt_open_backup) {
    isCopying = true
    val file = try {
      withContext(Dispatchers.IO) { BackupFiles.copyIn(context, document, File(BackupFiles.place(context, "in"), "backup.swirlbackup")) }
    } finally {
      isCopying = false
    }
    read(RestoreDraft(file), null)
  }

  /** One of the automatic copies, which the engine reads where it is: a server's by its name. */
  fun open(copy: BackupCopy) = work(R.string.couldnt_open_backup) {
    val there = shown
    val draft = if (there == null) RestoreDraft(File(copy.path), isCopy = true)
    else RestoreDraft(File(copy.path), isCopy = true, isOnServer = true, copyName = File(copy.path).name, shownAt = there)
    read(draft, null)
  }

  fun unlock(password: String) = work(R.string.couldnt_open_backup) { restore?.let { read(it, password) } }

  private suspend fun read(draft: RestoreDraft, password: String?) {
    restore = draft.copy(isWorking = true)
    try {
      val preview = draft.copyName?.let { store.openCopy(it, password) } ?: store.open(draft.file.path, password)
      restore = draft.opened(preview)
    } catch (e: EngineException) {
      when (e.code) {
        "needsPassword", "wrongPassword" -> restore = draft.copy(needsPassword = true, isWrongPassword = e.code == "wrongPassword" && password != null)
        else -> {
          end(draft)
          throw e
        }
      }
    } catch (e: Exception) {
      end(draft)
      throw e
    }
  }

  fun change(draft: RestoreDraft) {
    if (restore != null) restore = draft
  }

  fun runRestore() = work(R.string.couldnt_restore) {
    val draft = restore ?: return@work
    val preview = draft.preview ?: return@work
    restore = draft.copy(isWorking = true)
    try {
      val summary = store.restore(
        preview, transfers = draft.transfers, settings = draft.settings, feeds = draft.feeds, connections = draft.connections, folders = draft.mappings(),
        fallbackFolder = draft.fallback, accounts = draft.accountChoices(), replacesExisting = draft.replaces, check = if (draft.checksFully) "full" else "quick",
        putsBackAppSettings = !draft.isOnServer)
      felt.tryEmit(true)
      // A server puts back its own settings and feeds once its engine starts again, which only happens there.
      val restart = if (draft.isOnServer) words(R.string.remote_restore_restart, swirl.remote.chosenServer?.name.orEmpty()) else words(R.string.restore_restart)
      val lines = summary.transfers?.let(::reportLines).orEmpty() + listOfNotNull(
        words(R.string.restore_connections, summary.connections).takeIf { summary.connections > 0 }, restart.takeIf { summary.needsRestart })
      outcome = Outcome(words(R.string.restored), lines, offersRestart = summary.needsRestart && !draft.isOnServer)
    } finally {
      // The engine forgets an opened backup once it's restored.
      restore = null
      if (!draft.isCopy && !draft.isOnServer) withContext(Dispatchers.IO) { BackupFiles.forget(draft.file) }
    }
  }

  fun cancelRestore() {
    val draft = restore ?: return
    end(draft)
  }

  private fun end(draft: RestoreDraft) {
    // Only the device that opened it knows its token: once another one is shown, there's nothing to close there.
    if (draft.shownAt == shown) draft.preview?.let { store.close(it) }
    restore = null
    if (!draft.isCopy && !draft.isOnServer) forgetLater(draft.file)
  }

  /** Also once the page's model is gone. */
  private fun forgetLater(file: File) {
    swirl.stores.scope.launch(Dispatchers.IO) { BackupFiles.forget(file) }
  }

  /** What a restore, a move or a repair did with the transfers. */
  private fun reportLines(report: RestoreReport): List<String> = listOfNotNull(
    words(R.string.restore_added, report.added), words(R.string.restore_replaced, report.replaced).takeIf { report.replaced > 0 },
    words(R.string.restore_already, report.alreadyHere).takeIf { report.alreadyHere > 0 }, words(R.string.restore_checking, report.checking).takeIf { report.checking > 0 },
    words(R.string.restore_without_files, report.withoutFiles).takeIf { report.withoutFiles > 0 }) + report.problems.take(20)

  /** Starts the engine again, which puts back what a restore brought for the settings and the feeds. */
  fun restartEngine() = work(R.string.couldnt_restore) { store.restartEngine() }

  // Moving in

  /** Copies the other app's folder into the cache and finds out whose it is. Nothing in it changes. */
  fun moveIn(tree: Uri, categories: List<TransferCategory>) = work(R.string.couldnt_move_in) {
    isCopying = true
    val folder = try {
      withContext(Dispatchers.IO) {
        val into = BackupFiles.place(context, "import")
        try {
          BackupFiles.copyTree(context, tree, into)
        } catch (e: BackupFiles.TooLarge) {
          BackupFiles.forget(into)
          throw IllegalStateException(words(R.string.too_large_folder))
        }
        into
      }
    } finally {
      isCopying = false
    }
    val draft = MoveInDraft(folder)
    moveIn = draft.copy(isWorking = true)
    val client = try {
      store.detect(folder.path)
    } catch (e: Exception) {
      cancelMoveIn()
      throw e
    }
    if (client == null) moveIn = draft.copy(needsClient = true) else scan(draft, client, categories)
  }

  /** The app the person says it's from. */
  fun scan(client: String, categories: List<TransferCategory>) = work(R.string.couldnt_move_in) { moveIn?.let { scan(it, client, categories) } }

  private suspend fun scan(draft: MoveInDraft, client: String, categories: List<TransferCategory>) {
    val where = draft.folder?.path ?: draft.serverFolder ?: return
    moveIn = draft.copy(isWorking = true, needsClient = false)
    try {
      val scan = store.scan(client, where)
      moveIn = draft.scanned(scan, categories)
      preview()
    } catch (e: Exception) {
      moveIn = draft.copy(needsClient = true)
      throw e
    } finally {
      // The engine has read all of it. A server's folder stays as it is there.
      val folder = draft.folder
      if (folder != null && moveIn?.scan != null) withContext(Dispatchers.IO) { BackupFiles.forget(folder) }
    }
  }

  fun change(draft: MoveInDraft) {
    if (moveIn == null) return
    moveIn = draft
    preview()
  }

  /** What would come in with the choices there are now, a moment after the last change. */
  private fun preview() {
    previewing?.cancel()
    previewing = viewModelScope.launch {
      delay(300)
      val draft = moveIn ?: return@launch
      val scan = draft.scan ?: return@launch
      val items = try {
        store.preview(scan, draft.choices())
      } catch (e: CancellationException) {
        throw e
      } catch (e: Exception) {
        emptyList()
      }
      moveIn?.let { now -> if (now.scan?.token == scan.token) moveIn = now.copy(items = items) }
    }
  }

  fun runMoveIn() = work(R.string.couldnt_move_in) {
    val draft = moveIn ?: return@work
    val scan = draft.scan ?: return@work
    moveIn = draft.copy(isWorking = true)
    try {
      val names = draft.categories.filterValues { it == NEW_CATEGORY }.keys.toList()
      val made = if (names.isEmpty()) emptyMap() else store.makeCategories(names)
      val report = store.bringIn(scan, draft.choices(made))
      felt.tryEmit(true)
      outcome = Outcome(words(R.string.moved_in), reportLines(report))
      store.close(scan)
      moveIn = null
    } catch (e: Exception) {
      moveIn = draft
      throw e
    }
  }

  fun cancelMoveIn() {
    val draft = moveIn ?: return
    previewing?.cancel()
    if (draft.shownAt == shown) draft.scan?.let { store.close(it) }
    moveIn = null
    draft.folder?.let(::forgetLater)
  }

  // Moving out and repairing

  /** Torrent files, a list for a spreadsheet and the magnet links, in a new folder inside `folder`: on a server, a folder there. */
  fun export(folder: String) = work(R.string.couldnt_export) {
    val isHere = shown == null
    val report = store.export(folder)
    felt.tryEmit(true)
    outcome = Outcome(
      words(R.string.exported), listOfNotNull(words(R.string.export_torrents_count, report.torrentFiles), words(R.string.export_links_count, report.linksOnly).takeIf { report.linksOnly > 0 }) +
        listOfNotNull(report.folder.takeIf { !isHere }) + report.problems.take(20), folder = report.folder.takeIf { isHere })
  }

  fun checkHealth() = viewModelScope.launch { isHealthy = runCatching { store.isHealthy() }.getOrNull() }

  fun repair(torrentFolders: List<String>) = work(R.string.couldnt_repair) {
    val report = store.repair(torrentFolders)
    felt.tryEmit(true)
    isHealthy = true
    outcome = Outcome(
      words(R.string.repaired), listOfNotNull(
        words(R.string.repair_set_aside).takeIf { report.wasDamaged }, words(R.string.repair_from_library, report.fromLibrary),
        words(R.string.repair_from_copies, report.fromBackups).takeIf { report.fromBackups > 0 }, words(R.string.repair_from_files, report.fromTorrentFiles).takeIf { report.fromTorrentFiles > 0 },
        words(R.string.repair_lost, report.lost).takeIf { report.lost > 0 }) + report.details.problems.take(20))
  }

  override fun onCleared() {
    cancelRestore()
    cancelMoveIn()
  }
}
