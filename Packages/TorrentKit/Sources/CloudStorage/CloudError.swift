import Foundation
import NetworkRoute

/// What can go wrong with cloud storage, sorted by what the person can do about it.
public enum CloudError: Error, Codable, Sendable, Equatable {
  case missingField(CloudField)
  /// The service doesn't know these keys, or they're mistyped.
  case invalidCredentials
  /// Backblaze's master key doesn't work with its S3 service.
  case masterKey
  /// The keys are right but aren't allowed to do this.
  case accessDenied
  /// The keys can look but not save.
  case readOnly
  case bucketNotFound(String)
  case wrongRegion(String?)
  case wrongClock
  case hostNotFound(String)
  case refused(String)
  case offline
  case timedOut
  case untrustedCertificate
  case noEncryption
  /// The server allows SSH connections, but not for files.
  case noFileAccess
  /// An SFTP server that nobody has said yes to. Nothing was sent to it, and the person can compare its key's fingerprint.
  case unknownServer(host: String, fingerprint: String)
  /// An SFTP server's key is different from the one saved.
  case serverChanged
  /// An SFTP server that shows a key that isn't one of those saved for it. It proved that the key is its own, nothing was
  /// sent, and the person can compare the new key's fingerprint and trust it.
  case serverKeyChanged(host: String, fingerprint: String)
  /// None of an SFTP server's keys has the fingerprint the person entered. Nothing was sent. `fingerprint` is the one it shows.
  case wrongFingerprint(host: String, fingerprint: String)
  /// What came over an encrypted connection was changed on the way, or came where the protocol allows nothing.
  case tampered
  case invalidPrivateKey
  case storageFull
  case notFound(String)
  case alreadyExists(String)
  /// More than one file could be the one that's meant.
  case unclearFile(String)
  case invalidName
  case fileTooLarge
  /// Sending needs this many bytes in memory at once, more than this device can spare.
  case notEnoughMemory(Int64)
  /// What the service has of this file isn't what was sent.
  case damaged(String)
  /// The file waiting to be uploaded is gone from this Mac.
  case fileMissing(String)
  case connectionRemoved
  case vaultUnavailable
  case vaultDamaged
  /// The service is overloaded or having trouble.
  case busy
  case server(String)
  /// The privacy settings don't let this go out now, in their words: what they need, such as the VPN, isn't there, or
  /// they turn it off. Nothing was sent another way. One that `waits` goes on by itself once the way is there.
  case route(String, waits: Bool)
  /// The service can't do this, such as making links on an FTP server.
  case unsupported
  /// A connection that an earlier version saved for a service this one doesn't work with, by its name (`RetiredService`).
  /// Nothing was sent.
  case retired(String)
  /// A folder can't go into itself, or into one of its own folders.
  case intoItself
  /// A file that's copied changed, or was removed, while it was read.
  case changedMeanwhile(String)
  /// There are more files than one copy or sync handles at once.
  case tooManyFiles(Int)
  /// Plain http to a server outside the person's own network, which would show the password to anyone on the way.
  case insecureAddress(String)
  /// What answers at the address isn't a WebDAV folder.
  case notWebDAV
  /// An SFTP connection's key in a device's secure hardware isn't there: it's another device's, or was removed.
  case deviceKeyMissing
  /// The key in this device's secure hardware didn't sign, because nobody confirmed it.
  case deviceKeyLocked
  /// The server asked something to let the person in, such as a one-time code, and nobody answered in time.
  case questionUnanswered
  /// What should be the person's SSH certificate isn't one, or not one for their key.
  case invalidCertificate
  /// The person's SSH certificate isn't valid now, and the server took nothing else.
  case certificateExpired
  /// The server showed a certificate that no trusted authority made for it, or one that isn't valid now. Nothing was sent.
  case untrustedHostCertificate(String)
  /// The server in between didn't connect on to the server, which can be its rule or the server not answering.
  case jumpRefused(host: String, target: String)
  /// The server wants a new password before it lets anyone in.
  case passwordExpired

  /// The fingerprint of a server's key that waits for the person to say yes to it, with the words for it, which end with it.
  public var serverFingerprint: String? {
    switch self {
    case .unknownServer(_, let fingerprint), .serverKeyChanged(_, let fingerprint), .wrongFingerprint(_, let fingerprint): fingerprint
    default: nil
    }
  }

  /// Problems that pass by themselves, so it's worth trying again later without asking.
  public var isTemporary: Bool {
    switch self {
    case .offline, .timedOut, .hostNotFound, .refused, .busy: true
    case .route(_, let waits): waits
    default: false
    }
  }

  static func from(_ error: any Error, host: String = "") -> any Error {
    if error is RouteError || error is ProxyError { return from(route: error, host: host) }
    guard let error = error as? URLError else { return error }
    let host = error.failingURL?.host() ?? host
    return switch error.code {
    case .cancelled: CancellationError()
    case .notConnectedToInternet, .networkConnectionLost, .dataNotAllowed, .internationalRoamingOff: CloudError.offline
    case .timedOut: CloudError.timedOut
    case .cannotFindHost, .dnsLookupFailed: CloudError.hostNotFound(host)
    case .cannotConnectToHost: CloudError.refused(host)
    case .secureConnectionFailed, .serverCertificateUntrusted, .serverCertificateHasBadDate, .serverCertificateHasUnknownRoot,
      .serverCertificateNotYetValid:
      CloudError.untrustedCertificate
    default: CloudError.server(error.localizedDescription)
    }
  }
}

extension CloudError: LocalizedError {
  public var errorDescription: String? {
    switch self {
    case .missingField: String(localized: "Fill in everything that’s needed to connect.")
    case .invalidCredentials:
      String(localized: "These credentials weren’t accepted. Check that they’re complete and haven’t been deleted or expired.")
    case .masterKey:
      String(localized: "Backblaze’s master key can’t be used here. Create an application key for your bucket and use that instead.")
    case .accessDenied:
      String(localized: "These credentials don’t have permission to do this. Change their permissions in your account’s settings.")
    case .readOnly: String(localized: "These credentials can see files but can’t save any. Swirl needs permission to read and write.")
    case .bucketNotFound(let name): String(localized: "There’s no bucket or container named “\(name)” in this account.")
    case .wrongRegion(let region?): String(localized: "This bucket is in another region. Change the region to “\(region)”.")
    case .wrongRegion(nil): String(localized: "This bucket is in another region. Check its region in your account.")
    case .wrongClock:
      String(localized: "This Mac’s date and time are wrong, so the service refused the connection. Correct them in System Settings.")
    case .hostNotFound(let host):
      String(localized: "The server “\(host)” couldn’t be found. Check the address and your internet connection.")
    case .refused(let host): String(localized: "“\(host)” isn’t accepting connections. Check the address and port.")
    case .offline: String(localized: "The internet connection was lost.")
    case .timedOut: String(localized: "The server took too long to answer.")
    case .untrustedCertificate:
      String(localized: "The server’s identity couldn’t be verified, so nothing was sent. Its certificate may be expired or self-signed.")
    case .noEncryption: String(localized: "This server doesn’t offer an encrypted connection.")
    case .noFileAccess: String(localized: "This server doesn’t offer SFTP.")
    case .unknownServer(let host, let fingerprint):
      String(localized: "You’re connecting to “\(host)” for the first time. To be sure that it’s really your server, compare the fingerprint of its key with the one its owner gives you: \(fingerprint)")
    case .serverChanged:
      String(localized: "This server isn’t the one you connected to before. Its key has changed, which can mean that someone is impersonating it. If you know why it changed, remove the connection and add it again.")
    case .serverKeyChanged(let host, let fingerprint):
      String(localized: "The key of “\(host)” isn’t the one it had when you connected before, so nothing was sent. Either the server was set up again or got a new key, or someone between you and the server is pretending to be it, for example on a public Wi-Fi. Ask the server’s owner whether its key changed and for its fingerprint, and only trust it if that’s this one: \(fingerprint)")
    case .wrongFingerprint(let host, let fingerprint):
      String(localized: "None of the keys of “\(host)” has the fingerprint you entered, so nothing was sent. Check that you copied all of it, and from this server. If it’s right, someone may be pretending to be the server. The key it shows has this fingerprint: \(fingerprint)")
    case .tampered:
      String(localized: "The connection was changed on its way to the server, which can mean that someone is interfering with it, so Swirl closed it. Try again later or on another network.")
    case .invalidPrivateKey:
      String(localized: "This private key couldn’t be read. Paste the whole key, including its first and last lines. If it has a passphrase, enter that as the password.")
    case .storageFull: String(localized: "There’s no space left in this storage, or it has reached its limit.")
    case .notFound(let name): String(localized: "“\(name)” no longer exists.")
    case .unclearFile(let name): String(localized: "More than one file there could be “\(name)”. Delete the right one in Cloud Storage.")
    case .alreadyExists(let name): String(localized: "There’s already something named “\(name)” here.")
    case .invalidName: String(localized: "This name can’t be used. Names can’t be empty, very long or contain a slash.")
    case .fileTooLarge: String(localized: "This file is larger than the service allows.")
    case .notEnoughMemory(let bytes):
      String(localized: "Sending this needs \(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .memory)) of memory at once, more than Swirl can use on this device. Save it somewhere else.")
    case .damaged(let name): String(localized: "The copy of “\(name)” in the cloud isn’t the same as what was sent.")
    case .fileMissing(let name): String(localized: "“\(name)” is no longer on this Mac, so it can’t be uploaded.")
    case .connectionRemoved: String(localized: "The connection was removed.")
    case .vaultUnavailable: String(localized: "This Mac can’t protect your keys with its Secure Enclave, so they weren’t saved.")
    case .vaultDamaged: String(localized: "Your saved connections couldn’t be unlocked. They only open on the Mac they were added on.")
    case .busy: String(localized: "The service is busy or having problems. Try again in a few minutes.")
    case .server(let reason): reason
    case .route(let reason, _): reason
    case .unsupported: String(localized: "This service can’t do that.")
    case .retired(let name):
      String(localized: "Swirl no longer works with \(name). Remove this connection, and choose another place for transfers that used it.")
    case .intoItself: String(localized: "A folder can’t be moved or copied into itself.")
    case .changedMeanwhile(let name): String(localized: "“\(name)” changed while it was being copied. Try again.")
    case .tooManyFiles(let most): String(localized: "There are more than \(most) files here, more than Swirl copies or keeps in step at once. Choose a folder with fewer files.")
    case .insecureAddress(let host):
      String(localized: "Without encryption, Swirl only sends a password to a server in your own network, and “\(host)” isn’t one. Use an address that starts with https.")
    case .notWebDAV:
      String(localized: "There’s no WebDAV folder at this address. For Nextcloud and ownCloud, the server’s address is enough. For a NAS, check its WebDAV settings for the address and port.")
    case .deviceKeyMissing:
      String(localized: "This connection signs in with a key that’s kept in the secure hardware of another device, or one that was removed. Make a new key on this device and add it to the server.")
    case .deviceKeyLocked:
      String(localized: "The key on this device didn’t sign, because it wasn’t confirmed. Try again, and confirm it when you’re asked.")
    case .questionUnanswered:
      String(localized: "The server asked something before it lets you in, such as a code, and it wasn’t answered. Try again, and answer it in Swirl.")
    case .invalidCertificate:
      String(localized: "This certificate couldn’t be read, or isn’t for this key. Use the whole line of the -cert.pub file that belongs to your key.")
    case .certificateExpired:
      String(localized: "Your certificate for this key isn’t valid now, and the server didn’t accept anything else. Ask whoever issued it for a new one.")
    case .untrustedHostCertificate(let host):
      String(localized: "The certificate that “\(host)” shows isn’t valid for it, so nothing was sent: it expired, was made for another name, or wasn’t signed by an authority you trust.")
    case .jumpRefused(let host, let target):
      String(localized: "“\(host)” didn’t connect on to “\(target)”. Check the address and port, and that the server in between allows forwarding.")
    case .passwordExpired:
      String(localized: "The server wants you to choose a new password before it lets you in. Change it with another SSH app first, then enter the new one here.")
    }
  }
}
