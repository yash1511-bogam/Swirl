package app.bitrig.swirl.engine

import kotlinx.serialization.Serializable

/** A folder or file in one of the connected services. */
@Serializable
data class CloudLocation(val account: String, val path: String = "") {
  companion object {
    /** The engine writes them as "account/path". */
    fun parse(text: String) = CloudLocation(text.substringBefore('/'), text.substringAfter('/', ""))
  }

  /** How the engine keeps it: "account/path". */
  val text get() = if (path.isEmpty()) account else "$account/$path"
}

/** The services files can be saved to, with what each one needs, in the order it's asked for. */
@Serializable
enum class CloudProvider(val title: String, val fields: List<CloudField>) {
  backblaze("Backblaze B2", listOf(CloudField.keyID, CloudField.secretKey, CloudField.bucket)),
  r2("Cloudflare R2", listOf(CloudField.accountID, CloudField.keyID, CloudField.secretKey, CloudField.bucket)),
  s3("Amazon S3", listOf(CloudField.keyID, CloudField.secretKey, CloudField.region, CloudField.bucket)),
  azure("Azure Blob Storage", listOf(CloudField.accountName, CloudField.secretKey, CloudField.bucket)),
  gcs("Google Cloud Storage", listOf(CloudField.keyID, CloudField.secretKey, CloudField.bucket)),
  sftp("SFTP", listOf(CloudField.host, CloudField.port, CloudField.username, CloudField.password, CloudField.privateKey)),
  ftp("FTP", listOf(CloudField.host, CloudField.port, CloudField.security, CloudField.username, CloudField.password)),
  /** Nextcloud, ownCloud, a NAS or any other WebDAV server, at the address in [CloudField.host]. */
  webdav("WebDAV", listOf(CloudField.host, CloudField.username, CloudField.password)),
  /** A shared folder on a computer or NAS in the home network. */
  smb("SMB", listOf(CloudField.host, CloudField.port, CloudField.share, CloudField.folder, CloudField.security, CloudField.username, CloudField.password, CloudField.domain)),
  /**
   * A connection that an earlier version saved for a service Swirl no longer works with (Box, OneDrive, Google Drive, Dropbox).
   * The engine keeps it, never contacts it and only lets it be removed. It's never offered as a new connection, and it's what
   * a name this app doesn't know reads as.
   */
  retired("Retired", emptyList()),
  ;

  fun isOptional(field: CloudField) =
    field == CloudField.port || (this == sftp && (field == CloudField.password || field == CloudField.privateKey)) ||
      (this == smb && (field == CloudField.folder || field == CloudField.password || field == CloudField.domain))

  /** Where the service explains how to get its keys. */
  val guide: String?
    get() = when (this) {
      backblaze -> "https://www.backblaze.com/docs/cloud-storage-create-and-manage-app-keys"
      r2 -> "https://developers.cloudflare.com/r2/api/tokens/"
      s3 -> "https://docs.aws.amazon.com/IAM/latest/UserGuide/id_credentials_access-keys.html"
      azure -> "https://learn.microsoft.com/azure/storage/common/storage-account-keys-manage"
      gcs -> "https://cloud.google.com/storage/docs/authentication/hmackeys"
      webdav -> "https://docs.nextcloud.com/server/latest/user_manual/en/session_management.html"
      sftp, ftp, smb, retired -> null
    }
}

@Serializable
enum class CloudField(val isSecret: Boolean = false, val isCredential: Boolean = true) {
  keyID, secretKey(isSecret = true), accountID, accountName, region(isCredential = false), bucket(isCredential = false),
  host(isCredential = false), port(isCredential = false), security(isCredential = false), username, password(isSecret = true),
  privateKey(isSecret = true),
  share(isCredential = false), folder(isCredential = false), domain,
}

enum class FtpSecurity { explicitTLS, implicitTLS, none }

/** How an SMB connection is protected, by the engine's names (`SMBSecurity`). */
enum class SmbSecurity { automatic, encrypted, guest }

/** A connected service, without its credentials: those never leave the engine. */
@Serializable
data class CloudAccount(
  val id: String,
  val provider: CloudProvider = CloudProvider.retired,
  val name: String = "",
  val added: Double = 0.0,
  val shown: Map<String, String> = emptyMap(),
  /** False when its keys can't delete files. Only sent right after connecting. */
  val canDelete: Boolean? = null,
  /** The engine's words for a connection to a service Swirl no longer works with. Such a connection can only be removed. */
  val retired: String? = null,
  /** How its files are encrypted before they're uploaded, without the passwords. */
  val encryption: CloudEncryption? = null,
  /** An SFTP connection's key on this phone, certificate, authorities and server in between, without anything that signs in. */
  val ssh: SshInfo? = null,
) {
  val isRetired get() = provider == CloudProvider.retired

  val detail: String
    get() = listOfNotNull(
      provider.title.takeIf { it != name },
      listOf(CloudField.bucket, CloudField.host).firstNotNullOfOrNull { field -> shown[field.name]?.takeIf { it.isNotEmpty() } },
    ).joinToString(" · ")
}

@Serializable
data class CloudState(val accounts: List<CloudAccount> = emptyList(), val problem: String? = null) {
  /** The connections that can be used: those of services Swirl no longer works with are left out. */
  val usable get() = accounts.filter { !it.isRetired }
}

@Serializable
data class CloudItem(
  val path: String,
  val isFolder: Boolean = false,
  val size: Long? = null,
  val modified: Double? = null,
  val remoteID: String? = null,
) {
  val name get() = path.substringAfterLast('/')
}

@Serializable
data class CloudItems(val items: List<CloudItem> = emptyList(), val hidden: Int = 0)

/** A file on its way to the cloud. */
@Serializable
data class Upload(
  val id: String,
  val name: String = "",
  val location: CloudLocation? = null,
  val account: String? = null,
  val size: Long = 0,
  val sent: Long = 0,
  val problem: String? = null,
  /** "waiting", "storageFull", "permission" or "other": what can be done about the problem. */
  val problemKind: String? = null,
  /** When it's tried again by itself, in seconds since 1970. */
  val nextTry: Double? = null,
) {
  val accountId get() = location?.account ?: account
}

/** @property held Whether the conditions hold back every transfer now, uploads too, which keep what they sent. */
@Serializable
data class UploadList(val items: List<Upload> = emptyList(), val finished: Int = 0, val done: List<FinishedUpload> = emptyList(), val held: Boolean = false)

/** Everything on its way to the cloud arrived: how many files since the last time, and the name of the last one. */
@Serializable
data class UploadsFinished(val count: Int = 0, val name: String = "")

/** A file from this device that arrived, with how sure it is that it arrived whole. */
@Serializable
data class FinishedUpload(
  val id: String,
  val name: String = "",
  val location: CloudLocation? = null,
  val size: Long = 0,
  /** "checked", "sizeMatches" or "notChecked". */
  val verification: String = "notChecked",
  /** Whether reading it back from the service can say more. */
  val canCompare: Boolean = false,
  val isComparing: Boolean = false,
  /** Why reading it back went wrong, or that what's there isn't what was sent. */
  val problem: String? = null,
) {
  val accountId get() = location?.account
}

@Serializable
data class Feed(
  val id: String,
  val url: String = "",
  val title: String = "",
  val autoDownloadFilter: String = "",
  val lastRefreshed: Double? = null,
  /** The site's own page. */
  val homepage: String? = null,
  /** Seconds between looks that the person chose, or null for the usual. */
  val interval: Double? = null,
  /** How often the feed asks to be looked at. */
  val askedInterval: Double? = null,
  val nextRefresh: Double? = null,
  val lastChecked: Double? = null,
  /** Errors in a row, each of which makes the break before the next look longer. */
  val failures: Int = 0,
  /** Why the last look didn't work. */
  val problem: String? = null,
  /** The server asked not to be asked again before then. */
  val retryAfter: Double? = null,
  /** A login for it is in the engine's encrypted store. It's never sent here. */
  val hasLogin: Boolean = false,
  /** The rule made from `autoDownloadFilter`. */
  val filterRule: String? = null,
) {
  /** The break between looks as the engine keeps it (`FeedSchedule.interval`): the person's own or the usual, but not shorter than the feed asks, up to six hours of that. */
  val refreshInterval: Double get() = (interval ?: 1_800.0).coerceIn(300.0, 86_400.0).coerceAtLeast((askedInterval ?: 0.0).coerceIn(0.0, 21_600.0)).coerceAtMost(86_400.0)
}

@Serializable
data class FeedItem(
  val id: String,
  val feedID: String = "",
  val title: String = "",
  val link: String? = null,
  val torrentURL: String? = null,
  val published: Double? = null,
  val size: Long? = null,
  val isRead: Boolean = false,
  val isDownloaded: Boolean = false,
  val magnetURI: String? = null,
  val infoHash: String? = null,
  val seeds: Int? = null,
  val peers: Int? = null,
  /** What the feed files it under. */
  val categories: List<String> = emptyList(),
  /** When the engine first saw it. */
  val firstSeen: Double? = null,
  /** How often a rule tried to add it so far, while that goes on. */
  val attempts: Int? = null,
  /** The rule that's adding it. */
  val pickedBy: String? = null,
  /** Why it couldn't be added the last time. */
  val problem: String? = null,
) {
  /** Feeds can link to anything, also to other apps. Only web pages are opened. */
  val webPage get() = link?.takeIf { it.startsWith("https://", true) || it.startsWith("http://", true) }
}

@Serializable
data class FeedState(
  val feeds: List<Feed> = emptyList(),
  val items: Map<String, List<FeedItem>> = emptyMap(),
  val isRefreshing: Boolean = false,
  val lastError: String? = null,
  /** Whether any rule downloads by itself, so that feeds are looked at while the app is closed too. */
  val downloadsAutomatically: Boolean = false,
) {
  val unread get() = items.values.sumOf { list -> list.count { !it.isRead } }
  fun unread(id: String) = items[id]?.count { !it.isRead } ?: 0
}
