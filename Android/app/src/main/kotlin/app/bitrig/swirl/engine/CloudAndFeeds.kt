package app.bitrig.swirl.engine

import kotlinx.serialization.Serializable

/** A folder or file in one of the connected services. */
@Serializable
data class CloudLocation(val account: String, val path: String = "") {
  companion object {
    /** The engine writes them as "account/path". */
    fun parse(text: String) = CloudLocation(text.substringBefore('/'), text.substringAfter('/', ""))
  }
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
  box("Box", listOf(CloudField.clientID, CloudField.clientSecret, CloudField.enterpriseID)),
  oneDrive("OneDrive for Business", listOf(CloudField.tenantID, CloudField.clientID, CloudField.clientSecret, CloudField.userEmail)),
  ;

  fun isOptional(field: CloudField) =
    field == CloudField.port || (this == sftp && (field == CloudField.password || field == CloudField.privateKey))

  /** Where the service explains how to get its keys. */
  val guide: String?
    get() = when (this) {
      backblaze -> "https://www.backblaze.com/docs/cloud-storage-create-and-manage-app-keys"
      r2 -> "https://developers.cloudflare.com/r2/api/tokens/"
      s3 -> "https://docs.aws.amazon.com/IAM/latest/UserGuide/id_credentials_access-keys.html"
      azure -> "https://learn.microsoft.com/azure/storage/common/storage-account-keys-manage"
      gcs -> "https://cloud.google.com/storage/docs/authentication/hmackeys"
      box -> "https://developer.box.com/guides/authentication/client-credentials/"
      oneDrive -> "https://learn.microsoft.com/graph/auth-v2-service"
      sftp, ftp -> null
    }
}

@Serializable
enum class CloudField(val isSecret: Boolean = false, val isCredential: Boolean = true) {
  keyID, secretKey(isSecret = true), accountID, accountName, region(isCredential = false), bucket(isCredential = false),
  host(isCredential = false), port(isCredential = false), security(isCredential = false), username, password(isSecret = true),
  privateKey(isSecret = true), clientID, clientSecret(isSecret = true), enterpriseID, tenantID, userEmail,
}

enum class FtpSecurity { explicitTLS, implicitTLS, none }

/** A connected service, without its credentials: those never leave the engine. */
@Serializable
data class CloudAccount(
  val id: String,
  val provider: CloudProvider = CloudProvider.s3,
  val name: String = "",
  val added: Double = 0.0,
  val shown: Map<String, String> = emptyMap(),
  /** False when its keys can't delete files. Only sent right after connecting. */
  val canDelete: Boolean? = null,
) {
  val detail: String
    get() = listOfNotNull(
      provider.title.takeIf { it != name },
      listOf(CloudField.bucket, CloudField.host).firstNotNullOfOrNull { field -> shown[field.name]?.takeIf { it.isNotEmpty() } },
    ).joinToString(" · ")
}

@Serializable
data class CloudState(val accounts: List<CloudAccount> = emptyList(), val problem: String? = null)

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
data class CloudItems(val items: List<CloudItem> = emptyList())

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
) {
  val accountId get() = location?.account ?: account
}

@Serializable
data class UploadList(val items: List<Upload> = emptyList(), val finished: Int = 0)

@Serializable
data class Feed(
  val id: String,
  val url: String = "",
  val title: String = "",
  val autoDownloadFilter: String = "",
  val lastRefreshed: Double? = null,
)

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
) {
  val unread get() = items.values.sumOf { list -> list.count { !it.isRead } }
  fun unread(id: String) = items[id]?.count { !it.isRead } ?: 0
}
