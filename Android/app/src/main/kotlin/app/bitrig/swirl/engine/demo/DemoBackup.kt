package app.bitrig.swirl.engine.demo

import app.bitrig.swirl.engine.*
import kotlinx.serialization.builtins.MapSerializer
import kotlinx.serialization.builtins.serializer
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonPrimitive

/**
 * The `backup.` and `import.` methods of the sample engine, for debug builds, as Engine+Backup.swift answers them. A backup "made on a
 * Mac" opens with any path, and one whose path has "password" in it asks for the password "swirl". Nothing is written or read.
 */
internal class DemoBackup(
  private val send: (String, String) -> Unit,
  private val torrents: () -> List<Torrent>,
  /** Adds a paused sample transfer, as an import brings them. */
  private val add: (name: String, size: Long) -> Unit,
) {
  private val json = EngineClient.json
  private var hasPassword = false
  private var copies = listOf(BackupCopy("$FOLDER/Swirl Automatic Backup 2026-03-28 09-00-00.swirlbackup", DemoData.now() - 86_400, 184_320))

  private fun state() = BackupState(copies = copies, hasAutomaticPassword = hasPassword, automaticCopiesEncrypted = hasPassword, folder = FOLDER)
  fun sendState() = send("backups", json.encodeToString(BackupState.serializer(), state()))

  private fun JsonObject.text(key: String) = this[key]?.jsonPrimitive?.contentOrNull
  private fun JsonObject.texts(key: String) = (this[key] as? JsonArray)?.map { it.jsonPrimitive.content }

  fun answer(method: String, args: JsonObject): JsonElement = when (method) {
    "backup.state" -> json.encodeToJsonElement(BackupState.serializer(), state())
    "backup.create" -> {
      val isEncrypted = !args.text("password").isNullOrEmpty()
      val sections = listOf("settings.1", "files.1") + if (isEncrypted) listOf("secrets.cloud.1") else emptyList()
      json.encodeToJsonElement(BackupSummary.serializer(), BackupSummary(args.text("path").orEmpty(), torrents().size, sections, isEncrypted, 48_000L + torrents().size * 2_000L))
    }
    "backup.open" -> {
      // An automatic copy by its file name, as a device opens one of a server's (Engine+BackupFromAfar.swift), or a file by its path.
      val path = args.text("copy")?.let { name -> copies.firstOrNull { it.path.substringAfterLast('/') == name }?.path ?: throw EngineException(null, "Missing: copy", "missing") }
        ?: args.text("path").orEmpty()
      val password = args.text("password").orEmpty()
      if (path.contains("password", ignoreCase = true)) {
        if (password.isEmpty()) throw EngineException(null, "This backup has a password. Enter it to open the backup.", "needsPassword")
        if (password != "swirl") throw EngineException(null, "That isn’t the backup’s password.", "wrongPassword")
      }
      json.encodeToJsonElement(BackupPreview.serializer(), preview(path.contains("password", ignoreCase = true)))
    }
    "backup.restore" -> {
      val count = args["only"]?.jsonArray?.size ?: torrents().size
      val report = RestoreReport(added = count / 2, alreadyHere = count - count / 2, checking = count / 4)
      json.encodeToJsonElement(RestoreSummary.serializer(), RestoreSummary(report, connections = if (args.text("connections") == "false") 0 else 1, needsRestart = true))
    }
    "backup.makeCopy" -> {
      val copy = BackupCopy("$FOLDER/Swirl Automatic Backup 2026-03-29 09-00-00.swirlbackup", DemoData.now(), 190_464)
      copies = (listOf(copy) + copies).distinctBy { it.path }.take(5)
      sendState()
      json.encodeToJsonElement(BackupCopy.serializer(), copy)
    }
    "backup.setPassword" -> {
      hasPassword = !args.text("password").isNullOrEmpty()
      sendState()
      JsonNull
    }
    "backup.close", "backup.cancel", "backup.platform", "import.close" -> JsonNull
    "backup.export" -> {
      val count = args.texts("ids")?.size ?: torrents().size
      json.encodeToJsonElement(ExportReport.serializer(), ExportReport("${args.text("folder").orEmpty()}/Swirl Transfers 2026-03-29 09.00", maxOf(count - 1, 0), linksOnly = minOf(count, 1)))
    }
    "backup.health" -> json.encodeToJsonElement(LibraryHealth.serializer(), LibraryHealth(true))
    "backup.repair" -> json.encodeToJsonElement(RepairReport.serializer(), RepairReport(fromLibrary = torrents().size))
    "import.detect" -> {
      val folder = args.text("folder").orEmpty().lowercase()
      val client = listOf("qbittorrent" to "qBittorrent", "bt_backup" to "qBittorrent", "transmission" to "transmission", "deluge" to "deluge", "utorrent" to "uTorrent")
        .firstOrNull { folder.contains(it.first) }?.second
      json.encodeToJsonElement(DetectedClient.serializer(), DetectedClient(client))
    }
    "import.scan" -> json.encodeToJsonElement(ImportScan.serializer(), scan(args.text("client") ?: "qBittorrent", args.text("folder").orEmpty()))
    "import.preview" -> json.encodeToJsonElement(ImportPreviewList.serializer(), ImportPreviewList(previewItems(args.texts("only"))))
    "import.makeCategories" -> json.encodeToJsonElement(
      MapSerializer(String.serializer(), String.serializer()), args.texts("names").orEmpty().associateWith { it.lowercase().replace(' ', '-') })
    "import.run" -> {
      val items = previewItems(args.texts("only")).filter { !it.isAlreadyHere }
      items.forEach { add(it.name, it.size) }
      json.encodeToJsonElement(RestoreReport.serializer(), RestoreReport(added = items.size, alreadyHere = SAMPLES.size - items.size, checking = items.count { it.filesFound }))
    }
    else -> throw EngineException(null, "The sample engine doesn’t know $method.", "unknownMethod")
  }

  private fun preview(isEncrypted: Boolean): BackupPreview {
    val list = torrents()
    return BackupPreview(
      token = "demo-backup",
      about = BackupAbout(DemoData.now() - 3_600, "macOS", "2.4", isEncrypted),
      transfers = list.map { BackupTransfer(it.id, it.name, it.totalSize, it.progress, "/Users/sam/Downloads", it.destination, it.category, it.labels) },
      folders = listOf("/Users/sam/Downloads", "/Volumes/Films"),
      suggestions = listOf(FolderMapping("/Users/sam/Downloads", list.firstOrNull()?.savePath ?: "/storage/emulated/0/Download/Swirl")),
      accounts = listOf(BackupAccount("4C1F7A52-1D1E-4E0B-9A41-0D2C3B4A5F60", "Backblaze B2", isHere = false, comesAlong = isEncrypted)),
      connections = if (isEncrypted) listOf(BackupConnection("4C1F7A52-1D1E-4E0B-9A41-0D2C3B4A5F60", "Backblaze B2")) else emptyList(),
      hasSettings = true, categoryCount = 3, feedCount = 2, ruleCount = 1, hasFeedLogins = isEncrypted,
    )
  }

  private fun scan(client: String, folder: String) = ImportScan(
    token = "demo-import", client = client, folder = folder,
    transfers = SAMPLES.map { ImportedItem(it.id, it.name, it.folder, it.category, state = it.state) },
    problems = listOf("“broken.fastresume” couldn’t be read."),
    categories = listOf(ImportedCategory("Films", 1), ImportedCategory("Linux", 2)),
    folders = listOf("/home/sam/Downloads", "/mnt/films"),
    suggestions = listOf(FolderMapping("/home/sam/Downloads", "/storage/emulated/0/Download/Swirl")),
  )

  private fun previewItems(only: List<String>?) = SAMPLES.filter { only == null || it.id in only }.map { sample ->
    ImportPreviewItem(
      sample.id, sample.name, "/storage/emulated/0/Download/Swirl", isAlreadyHere = torrents().any { it.name == sample.name },
      filesFound = sample.progress > 0, size = sample.size, progress = sample.progress, category = sample.category?.lowercase(),
      notes = if (sample.state == "paused") listOf("It was paused in the other app.") else emptyList(),
    )
  }

  private data class Sample(val id: String, val name: String, val folder: String, val size: Long, val progress: Double, val category: String?, val state: String)

  private companion object {
    const val FOLDER = "/storage/emulated/0/Android/data/app.bitrig.swirl/files/Backups"
    val SAMPLES = listOf(
      Sample("5f2b0c3e9d8a7b6c5d4e3f2a1b0c9d8e7f6a5b4c", "debian-12.5.0-amd64-netinst.iso", "/home/sam/Downloads", 658_505_728, 1.0, "Linux", "active"),
      Sample("8a7b6c5d4e3f2a1b0c9d8e7f6a5b4c3d2e1f0a9b", "Big Buck Bunny (2008) [1080p]", "/mnt/films", 928_670_754, 0.42, "Films", "paused"),
      Sample("1b0c9d8e7f6a5b4c3d2e1f0a9b8c7d6e5f4a3b2c", "archlinux-2026.03.01-x86_64.iso", "/home/sam/Downloads", 1_203_798_016, 0.0, "Linux", "stopped"),
    )
  }
}
