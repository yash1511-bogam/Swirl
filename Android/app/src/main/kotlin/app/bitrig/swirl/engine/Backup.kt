package app.bitrig.swirl.engine

import kotlinx.serialization.Serializable
import kotlinx.serialization.json.JsonObject

// Backups, automatic copies, moving in from other apps and out of Swirl, and repairs, as Engine+Backup.swift says them.
// Docs/MOBILE.md has the methods. Dates are seconds since 1970.

/** The `backups` event: what's under way, and the automatic copies, the newest first. */
@Serializable
data class BackupState(
  val work: BackupWork? = null,
  val copies: List<BackupCopy> = emptyList(),
  /** Why the last automatic copy couldn't be made, in words. */
  val automaticProblem: String? = null,
  /** A restore brought settings or feeds, which come once the engine starts again. */
  val waitsForRestart: Boolean = false,
  /** Automatic copies are encrypted with a password kept on this device, and have the connections' keys. */
  val hasAutomaticPassword: Boolean = false,
  /** The same under a name that remote control passes on, since a server takes out every member that's named like a password. */
  val automaticCopiesEncrypted: Boolean = false,
  /** Where automatic copies go. */
  val folder: String = "",
)

/** One thing at a time: "backup", "automatic", "opening", "restore", "scan", "importing", "export" or "repair". */
@Serializable
data class BackupWork(
  val kind: String = "",
  /** "preparing", "writing", "reading", "checking", "adding", "exporting" or "repairing", once it says. */
  val stage: String? = null,
  val done: Int? = null,
  val total: Int? = null,
  /** What it's on, such as a transfer's name. */
  val item: String? = null,
) {
  /** From 0 to 1, when it's known. */
  val fraction: Double? get() = if (done != null && total != null && total > 0) (done.toDouble() / total).coerceIn(0.0, 1.0) else null
}

@Serializable
data class BackupCopy(val path: String = "", val date: Double = 0.0, val size: Long = 0)

/** What `backup.create` wrote. Without a password, the sections that start with "secrets." aren't in it. */
@Serializable
data class BackupSummary(val path: String = "", val transfers: Int = 0, val sections: List<String> = emptyList(), val isEncrypted: Boolean = false, val bytes: Long = 0)

/** A folder of another device or app ("D:\Torrents" too), and where it is here. */
@Serializable
data class FolderMapping(val from: String = "", val to: String = "")

/** What `backup.open` read and checked, before anything changes. Restore it with its `token`. */
@Serializable
data class BackupPreview(
  val token: String = "",
  val about: BackupAbout = BackupAbout(),
  val transfers: List<BackupTransfer> = emptyList(),
  /** Every folder that its transfers, settings and categories name, as the other device wrote them. */
  val folders: List<String> = emptyList(),
  /** Where those folders probably are here. */
  val suggestions: List<FolderMapping> = emptyList(),
  /** The cloud connections its transfers, categories and usual place name. */
  val accounts: List<BackupAccount> = emptyList(),
  /** The connections it has with their keys, which only a backup with a password can. */
  val connections: List<BackupConnection> = emptyList(),
  val hasSettings: Boolean = false,
  val categoryCount: Int = 0,
  val feedCount: Int = 0,
  val ruleCount: Int = 0,
  val hasFeedLogins: Boolean = false,
  val hasProxyPassword: Boolean = false,
)

/** "macOS", "iOS", "iPadOS" or "Android". */
@Serializable
data class BackupAbout(val created: Double = 0.0, val system: String = "", val appVersion: String? = null, val isEncrypted: Boolean = false)

@Serializable
data class BackupTransfer(
  val id: String = "",
  val name: String = "",
  val size: Long = 0,
  /** From 0 to 1, as it was when the backup was made. */
  val progress: Double = 0.0,
  /** On the device that made the backup. */
  val savePath: String = "",
  /** "account/path" when its files went to the cloud. */
  val destination: String? = null,
  val category: String? = null,
  val labels: List<String> = emptyList(),
)

@Serializable
data class BackupAccount(
  val id: String = "",
  val name: String? = null,
  val provider: CloudProvider? = null,
  /** This device has a connection with the same ID. */
  val isHere: Boolean = false,
  /** The backup has it, with its keys. */
  val comesAlong: Boolean = false,
)

@Serializable
data class BackupConnection(val id: String = "", val name: String = "", val provider: CloudProvider? = null)

/** What `backup.restore` did. `platform` is the app's own settings from a backup made on Android, for the app to put back. */
@Serializable
data class RestoreSummary(val transfers: RestoreReport? = null, val connections: Int = 0, val needsRestart: Boolean = false, val platform: JsonObject? = null)

/** What a restore, an import or a repair did with the transfers. */
@Serializable
data class RestoreReport(
  val added: Int = 0,
  /** Ones that were here already and took the backup's state. */
  val replaced: Int = 0,
  val alreadyHere: Int = 0,
  /** Ones whose files are being checked in full. */
  val checking: Int = 0,
  /** Ones whose files weren't found, which start again once they're resumed. */
  val withoutFiles: Int = 0,
  val problems: List<String> = emptyList(),
  val ids: List<String> = emptyList(),
)

/** What `backup.export` wrote into a new folder: torrent files, "Transfers.csv" and "Magnet Links.txt". */
@Serializable
data class ExportReport(val folder: String = "", val torrentFiles: Int = 0, val linksOnly: Int = 0, val problems: List<String> = emptyList())

@Serializable
data class RepairReport(
  /** The library's file was damaged, and was put aside at `setAside` for a new one. */
  val wasDamaged: Boolean = false,
  val setAside: String? = null,
  val fromLibrary: Int = 0,
  val fromBackups: Int = 0,
  val fromTorrentFiles: Int = 0,
  /** Rows of the library that couldn't be read at all. */
  val lost: Int = 0,
  val details: RestoreReport = RestoreReport(),
)

@Serializable
data class LibraryHealth(val isHealthy: Boolean = true)

/** "qBittorrent", "transmission", "deluge" or "uTorrent", or nothing when the folder isn't one of theirs. */
@Serializable
data class DetectedClient(val client: String? = null)

/** What `import.scan` read of another app's list. Nothing there changes. Bring it in with its `token`. */
@Serializable
data class ImportScan(
  val token: String = "",
  val client: String = "",
  val folder: String = "",
  val transfers: List<ImportedItem> = emptyList(),
  /** Files that couldn't be read, with why, in words. */
  val problems: List<String> = emptyList(),
  /** The other app's categories, with how many transfers each has. */
  val categories: List<ImportedCategory> = emptyList(),
  val folders: List<String> = emptyList(),
  val suggestions: List<FolderMapping> = emptyList(),
)

/** `state` is what it was doing in the other app: "active", "forced", "paused" or "stopped". */
@Serializable
data class ImportedItem(
  val id: String = "",
  val name: String = "",
  val folder: String = "",
  val category: String? = null,
  val labels: List<String> = emptyList(),
  val state: String = "active",
  /** Without one, it's a link whose files the other app didn't know yet. */
  val hasTorrent: Boolean = true,
)

@Serializable
data class ImportedCategory(val name: String = "", val count: Int = 0)

@Serializable
data class ImportPreviewList(val items: List<ImportPreviewItem> = emptyList())

/** One transfer of an import before it's done: whether it's new, and whether something with its name is where it's looked for. */
@Serializable
data class ImportPreviewItem(
  val id: String = "",
  val name: String = "",
  val folder: String = "",
  val isAlreadyHere: Boolean = false,
  val filesFound: Boolean = false,
  val size: Long = 0,
  val progress: Double = 0.0,
  /** Swirl's category it goes into, by its ID. */
  val category: String? = null,
  val labels: List<String> = emptyList(),
  val notes: List<String> = emptyList(),
)
