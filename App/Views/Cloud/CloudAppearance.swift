import CloudStorage
import SwiftUI

/// Names, symbols and wording for each cloud service.
extension CloudProvider {
  /// The service's own name, which isn't translated.
  var title: String {
    switch self {
    case .backblaze: "Backblaze B2"
    case .r2: "Cloudflare R2"
    case .s3: "Amazon S3"
    case .azure: "Azure Blob Storage"
    case .gcs: "Google Cloud Storage"
    case .sftp: "SFTP"
    case .ftp: "FTP"
    case .webdav: "WebDAV"
    case .smb: "SMB"
    // A connection that an earlier version saved for a service this one doesn't work with: `CloudAccount.retired` names it.
    case .retired: String(localized: "No Longer Supported")
    }
  }

  /// The company's own logo. SFTP and FTP belong to no company, so they show a server.
  var logo: Image {
    switch self {
    case .sftp, .ftp, .smb: Image(systemName: "server.rack")
    // A standard that belongs to no company, for Nextcloud, ownCloud and NAS devices, which keep their own names and logos.
    case .webdav: Image(systemName: "externaldrive.connected.to.line.below")
    case .retired: Image(systemName: "icloud.slash")
    default: Image("Cloud-\(rawValue)")
    }
  }

  /// Where to get what it needs.
  var guide: String {
    switch self {
    case .backblaze:
      String(localized: "In Backblaze, open Application Keys and add a key that can read and write your bucket. The master key doesn’t work here.")
    case .r2: String(localized: "In the Cloudflare dashboard, open R2 › API Tokens and create a token with Object Read & Write permission.")
    case .s3:
      String(localized: "In the AWS console, create an IAM user that can list, read, write and delete objects in your bucket, then create an access key for it.")
    case .azure: String(localized: "In the Azure portal, open your storage account › Access keys and copy one of the keys.")
    case .gcs:
      String(localized: "In the Google Cloud console, open Cloud Storage › Settings › Interoperability and create an HMAC key for a service account.")
    case .sftp: String(localized: "Use your server’s user name with a password or a private key. If the key has a passphrase, enter it as the password.")
    case .ftp: String(localized: "Use the user name and password from your server or hosting provider.")
    case .webdav:
      String(localized: "For Nextcloud and ownCloud, the server’s address is enough. Create an app password in their security settings and use it instead of your password. With two-step verification, only an app password works. For a NAS, use the WebDAV address and port from its settings. Uploads to Nextcloud and ownCloud continue after an interruption. Other servers start the file again.")
    case .smb:
      String(localized: "For a shared folder on a computer or NAS at home. Sign in with an account on it. SMB is meant for the home network: from elsewhere, use a VPN. Swirl signs everything, and encrypts it when the server has SMB 3.")
    // Never added, so there's nothing to get.
    case .retired: ""
    }
  }

  var guideURL: URL? {
    let text: String? =
      switch self {
      case .backblaze: "https://www.backblaze.com/docs/cloud-storage-create-and-manage-app-keys"
      case .r2: "https://developers.cloudflare.com/r2/api/tokens/"
      case .s3: "https://docs.aws.amazon.com/IAM/latest/UserGuide/id_credentials_access-keys.html"
      case .azure: "https://learn.microsoft.com/azure/storage/common/storage-account-keys-manage"
      case .gcs: "https://cloud.google.com/storage/docs/authentication/hmackeys"
      case .webdav: "https://docs.nextcloud.com/server/latest/user_manual/en/session_management.html"
      case .sftp, .ftp, .smb, .retired: nil
      }
    return text.flatMap(URL.init(string:))
  }

  func title(of field: CloudField) -> String {
    switch field {
    case .keyID:
      self == .backblaze ? String(localized: "Key ID") : self == .gcs ? String(localized: "Access Key") : String(localized: "Access Key ID")
    case .secretKey:
      switch self {
      case .backblaze: String(localized: "Application Key")
      case .azure: String(localized: "Access Key")
      case .gcs: String(localized: "Secret")
      default: String(localized: "Secret Access Key")
      }
    case .accountID: String(localized: "Account ID")
    case .accountName: String(localized: "Storage Account")
    case .region: String(localized: "Region")
    case .bucket: self == .azure ? String(localized: "Container") : String(localized: "Bucket")
    case .host: String(localized: "Server")
    case .port: String(localized: "Port")
    case .security: String(localized: "Security")
    case .username: String(localized: "User Name")
    case .password: String(localized: "Password")
    case .privateKey: String(localized: "Private Key")
    case .share: String(localized: "Shared Folder")
    case .folder: String(localized: "Folder")
    case .domain: String(localized: "Domain")
    }
  }

  /// An example in the empty field. These aren't translated.
  func example(of field: CloudField) -> String {
    switch field {
    case .region: "us-east-1"
    case .bucket: "my-files"
    case .host: self == .webdav ? "https://cloud.example.com" : self == .smb ? "nas.local" : "\(rawValue).example.com"
    case .port: self == .sftp ? "22" : self == .smb ? "445" : "21"
    case .share: "Media"
    default: ""
    }
  }
}

extension SMBSecurity {
  var title: String {
    switch self {
    case .automatic: String(localized: "Automatic (recommended)")
    case .encrypted: String(localized: "Always encrypted")
    case .guest: String(localized: "Guest without a password")
    }
  }

  /// Shown while a guest share is chosen.
  static var guestWarning: String {
    String(localized: "As a guest, nothing is signed or encrypted, so others on the network could read and change your files on the way. Only use this for a shared folder that’s open to everyone, at home.")
  }
}

extension FTPSecurity {
  var title: String {
    switch self {
    case .explicitTLS: String(localized: "TLS (recommended)")
    case .implicitTLS: String(localized: "TLS from the start")
    case .none: String(localized: "None")
    }
  }
}

/// A service's logo on a white tile, as the companies ask for, which also suits dark windows.
struct CloudIcon: View {
  let provider: CloudProvider
  var size: CGFloat = 32

  var body: some View {
    let shape = RoundedRectangle(cornerRadius: size * 0.24)
    Group {
      switch provider {
      case .sftp, .ftp, .webdav, .smb, .retired:
        provider.logo.font(.system(size: size * 0.44, weight: .medium)).foregroundStyle(Color(white: 0.35))
      default:
        // Amazon's logo is a tile of its own.
        provider.logo.resizable().scaledToFit().padding(provider == .s3 ? 0 : size * 0.15)
      }
    }
    .frame(width: size, height: size)
    .background(.white)
    .clipShape(shape)
    .overlay { shape.strokeBorder(.black.opacity(0.12), lineWidth: 0.5) }
    .accessibilityHidden(true)
  }
}

/// A problem, shown where it happened.
struct ProblemLabel: View {
  let text: String
  var isWarning = false

  var body: some View {
    Label {
      Text(text).fixedSize(horizontal: false, vertical: true)
    } icon: {
      Image(systemName: isWarning ? "exclamationmark.triangle.fill" : "xmark.octagon.fill")
    }
    .foregroundStyle(isWarning ? .orange : .red)
    .textSelection(.enabled)
  }
}
