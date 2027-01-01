package app.bitrig.swirl.store

import app.bitrig.swirl.engine.BackupCopy
import app.bitrig.swirl.engine.BackupPreview
import app.bitrig.swirl.engine.BackupState
import app.bitrig.swirl.engine.BackupSummary
import app.bitrig.swirl.engine.DetectedClient
import app.bitrig.swirl.engine.EngineClient
import app.bitrig.swirl.engine.ExportReport
import app.bitrig.swirl.engine.FolderMapping
import app.bitrig.swirl.engine.ImportPreviewItem
import app.bitrig.swirl.engine.ImportPreviewList
import app.bitrig.swirl.engine.ImportScan
import app.bitrig.swirl.engine.LibraryHealth
import app.bitrig.swirl.engine.RepairReport
import app.bitrig.swirl.engine.RestoreReport
import app.bitrig.swirl.engine.RestoreSummary
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.serialization.builtins.ListSerializer
import kotlinx.serialization.builtins.MapSerializer
import kotlinx.serialization.builtins.serializer
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.jsonObject

/**
 * Backups of everything Swirl knows, automatic copies, moving in from qBittorrent, Transmission, Deluge and µTorrent, moving out, and
 * repairing a damaged library. The engine does all of it, one thing at a time, with its progress in `state`; Docs/MOBILE.md has the
 * methods. Files are paths the engine can read and write, so what the person picks with the system's picker is copied into the cache
 * first, and a new backup is handed on from there.
 * @param restart Starts the engine again, which puts in place what a restore brought for the settings and the feeds.
 */
class BackupStore(private val context: StoreContext, private val prefs: Prefs, private val restart: suspend () -> Unit) {
  private val current = MutableStateFlow(BackupState())
  val state: StateFlow<BackupState> = current

  internal fun apply(state: BackupState) {
    current.value = state
  }

  private val client get() = context.client
  private val json get() = EngineClient.json

  /** Asks again, also for the copies in a folder that was just chosen. */
  suspend fun refresh(): BackupState = client.call(BackupState.serializer(), "backup.state").also { current.value = it }

  /** Writes everything into one file. With a password it's encrypted, and has the connections' keys, the feeds' logins and the proxy's password. */
  suspend fun create(path: String, password: String? = null): BackupSummary {
    client.call("backup.platform", "settings" to personal(prefs.values))
    return client.call(BackupSummary.serializer(), "backup.create", "path" to path, "password" to password)
  }

  /**
   * Reads a backup from its start to its end and checks it. Nothing changes. Without the password the EngineException's code is
   * "needsPassword", with a wrong one "wrongPassword", and "damaged" or "notABackup" for a file that isn't whole. A restore reads the
   * file once more, so its copy in the cache stays until `restore` or `close`.
   */
  suspend fun open(path: String, password: String? = null): BackupPreview = client.call(BackupPreview.serializer(), "backup.open", "path" to path, "password" to password)

  /** One of a server's automatic copies, by its file name, since the folder they're in is the server's own. */
  suspend fun openCopy(name: String, password: String? = null): BackupPreview =
    client.call(BackupPreview.serializer(), "backup.open", "copy" to name, "password" to password)

  /**
   * Brings back what's chosen. `accounts` maps the backup's connections to ones here, or to "" to save on this device instead. The app's
   * own settings come back at once; the engine's settings and the feeds once it starts again (`restartEngine`). A server's restore changes
   * the server, so the app's own choices that a backup made on Android has stay as they are here (`putsBackAppSettings`).
   */
  suspend fun restore(
    preview: BackupPreview, transfers: Boolean = true, settings: Boolean = true, feeds: Boolean = true, connections: Boolean = true,
    folders: List<FolderMapping> = preview.suggestions, fallbackFolder: String? = null, accounts: Map<String, String> = emptyMap(),
    only: Collection<String>? = null, replacesExisting: Boolean = false, check: String = "quick", putsBackAppSettings: Boolean = true,
  ): RestoreSummary {
    val summary = client.call(
      RestoreSummary.serializer(), "backup.restore", "token" to preview.token, "transfers" to transfers, "settings" to settings, "feeds" to feeds,
      "connections" to connections, "folders" to mappings(folders), "fallbackFolder" to fallbackFolder, "accounts" to accounts, "only" to only,
      "replacesExisting" to replacesExisting, "check" to check,
    )
    if (putsBackAppSettings) summary.platform?.let(::putBack)
    return summary
  }

  /** Forgets a backup that was opened and isn't restored. */
  fun close(preview: BackupPreview) = context.perform { call("backup.close", "token" to preview.token) }

  /** Stops what's under way. A backup that's being written is left out; a restore keeps what it brought so far. */
  fun cancel() = context.perform { call("backup.cancel") }

  /** An automatic copy now, whether or not one is due. */
  suspend fun makeCopy(): BackupCopy {
    client.call("backup.platform", "settings" to personal(prefs.values))
    return client.call(BackupCopy.serializer(), "backup.makeCopy")
  }

  /** For automatic copies, kept in this device's encrypted store. Null or empty forgets it. */
  suspend fun setPassword(password: String?) {
    client.call("backup.setPassword", "password" to password)
  }

  /** Every transfer's torrent file, a list of their links and one for a spreadsheet, in a new folder inside `folder`. */
  suspend fun export(folder: String, ids: Collection<String>? = null): ExportReport =
    client.call(ExportReport.serializer(), "backup.export", "folder" to folder, "ids" to ids)

  suspend fun isHealthy(): Boolean = client.call(LibraryHealth.serializer(), "backup.health").isHealthy

  /** Rebuilds the library from what's left of it, the newest automatic copies, and torrent files in `torrentFolders`. */
  suspend fun repair(torrentFolders: List<String> = emptyList(), dataFolders: List<String> = emptyList()): RepairReport =
    client.call(RepairReport.serializer(), "backup.repair", "torrentFolders" to torrentFolders, "dataFolders" to dataFolders)

  /** For what a restore brought for the settings and the feeds. Transfers go on a moment later. */
  suspend fun restartEngine() = restart()

  // The app's own settings

  /** The person's own choices of this app, for every backup from now on, the automatic ones too. */
  fun handIn(values: PrefValues) {
    val settings = personal(values)
    context.perform { call("backup.platform", "settings" to settings) }
  }

  /** Without what only this device knows. */
  private fun personal(values: PrefValues) = JsonObject(json.encodeToJsonElement(PrefValues.serializer(), values).jsonObject.filterKeys { it in PERSONAL })

  private fun putBack(platform: JsonObject) {
    val chosen = platform.filterKeys { it in PERSONAL }
    if (chosen.isEmpty()) return
    prefs.update {
      val now = json.encodeToJsonElement(PrefValues.serializer(), this).jsonObject
      // What a later version wrote and this one can't read leaves everything as it is.
      runCatching { json.decodeFromJsonElement(PrefValues.serializer(), JsonObject(now + chosen)) }.getOrDefault(this)
    }
  }

  // Other apps

  /** Which app's list the folder holds, if any: "qBittorrent", "transmission", "deluge" or "uTorrent". */
  suspend fun detect(folder: String): String? = client.call(DetectedClient.serializer(), "import.detect", "folder" to folder).client

  /** Reads another app's list. Nothing there changes, and the copy in the cache can go afterwards. */
  suspend fun scan(app: String, folder: String): ImportScan = client.call(ImportScan.serializer(), "import.scan", "client" to app, "folder" to folder)

  suspend fun preview(scan: ImportScan, choices: ImportChoices = ImportChoices(folders = scan.suggestions)): List<ImportPreviewItem> =
    client.call(ImportPreviewList.serializer(), "import.preview", *choices.arguments(scan)).items

  /** Makes Swirl categories for the other app's that don't have one yet: their names to their IDs, for `ImportChoices.categories`. */
  suspend fun makeCategories(names: List<String>): Map<String, String> =
    client.call(MapSerializer(String.serializer(), String.serializer()), "import.makeCategories", "names" to names)

  suspend fun bringIn(scan: ImportScan, choices: ImportChoices = ImportChoices(folders = scan.suggestions)): RestoreReport =
    client.call(RestoreReport.serializer(), "import.run", *choices.arguments(scan))

  fun close(scan: ImportScan) = context.perform { call("import.close", "token" to scan.token) }

  internal companion object {
    /** Of `PrefValues`: what the person chose. Whether the film was seen, what's held back and the folders used before stay here. */
    val PERSONAL = setOf(
      "usesMaterialYou", "reduceTransparency", "followsTilt", "haptics", "swipeRight", "swipeLeft", "isLeftHanded", "firstTab", "sort", "isSortReversed",
      "keepsScreenOnWhilePlaying", "checksForUpdates", "mediaOptions", "language",
    )

    fun mappings(folders: List<FolderMapping>) = EngineClient.json.encodeToJsonElement(ListSerializer(FolderMapping.serializer()), folders)
  }
}

/** How another app's transfers come in. Without `keepsStates`, all of them come paused, so that the other app can be closed first. */
data class ImportChoices(
  val folders: List<FolderMapping> = emptyList(),
  /** For transfers whose folder isn't here and isn't mapped. */
  val fallbackFolder: String? = null,
  /** The other app's categories by name, and Swirl's they go into, by ID. */
  val categories: Map<String, String> = emptyMap(),
  val categoriesBecomeLabels: Boolean = true,
  val keepsStates: Boolean = false,
  /** "quick" or "full". */
  val check: String = "quick",
  val only: Collection<String>? = null,
) {
  internal fun arguments(scan: ImportScan): Array<Pair<String, Any?>> = arrayOf(
    "token" to scan.token, "folders" to BackupStore.mappings(folders), "fallbackFolder" to fallbackFolder, "categories" to categories,
    "categoriesBecomeLabels" to categoriesBecomeLabels, "keepsStates" to keepsStates, "check" to check, "only" to only,
  )
}
