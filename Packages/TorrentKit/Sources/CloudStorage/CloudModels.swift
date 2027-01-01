import Foundation

/// The services files can be saved to. Each one works with keys the person creates for Swirl, or a server's address and
/// password, so none needs an app that's registered with the service.
public enum CloudProvider: String, Codable, Sendable, CaseIterable, Identifiable {
  case backblaze, r2, s3, azure, gcs, sftp, ftp
  /// A shared folder on a computer or NAS in the home network.
  case smb
  /// Nextcloud, ownCloud, a NAS or any other WebDAV server, at the address in `host`.
  case webdav
  /// A service that an earlier version saved connections for, and this one doesn't work with (`RetiredService`). Only such a
  /// connection has it, so that it can be shown and removed. It's never one to add, so it isn't among `allCases`.
  case retired

  /// The services a connection can be added for, in the order they're shown.
  public static let allCases: [CloudProvider] = [.backblaze, .r2, .s3, .azure, .gcs, .sftp, .ftp, .smb, .webdav]

  public var id: String { rawValue }

  /// A connection that an earlier version saved for a service this one doesn't work with reads as `retired`, so that the
  /// others still open. Nothing is ever saved as "retired" (`CloudAccount.encode(to:)`), and other names are refused as before.
  public init(from decoder: any Decoder) throws {
    let container = try decoder.singleValueContainer()
    let text = try container.decode(String.self)
    if let provider = CloudProvider(rawValue: text), provider != .retired {
      self = provider
    } else if RetiredService.kinds.contains(text) {
      self = .retired
    } else {
      throw DecodingError.dataCorruptedError(in: container, debugDescription: "No cloud service is called \(text).")
    }
  }

  /// What it needs to connect, in the order it's asked for.
  public var fields: [CloudField] {
    switch self {
    case .backblaze: [.keyID, .secretKey, .bucket]
    case .r2: [.accountID, .keyID, .secretKey, .bucket]
    case .s3: [.keyID, .secretKey, .region, .bucket]
    case .gcs: [.keyID, .secretKey, .bucket]
    case .azure: [.accountName, .secretKey, .bucket]
    case .ftp: [.host, .port, .security, .username, .password]
    case .sftp: [.host, .port, .username, .password, .privateKey]
    case .smb: [.host, .port, .share, .folder, .security, .username, .password, .domain]
    case .webdav: [.host, .username, .password]
    case .retired: []
    }
  }

  /// Fields that can be left empty.
  public func isOptional(_ field: CloudField) -> Bool {
    switch (self, field) {
    case (_, .port), (.sftp, .password), (.sftp, .privateKey): true
    // Some servers have accounts without a password, and only companies have domains.
    case (.smb, .folder), (.smb, .password), (.smb, .domain): true
    default: false
    }
  }
}

/// One piece of a connection's details.
public enum CloudField: String, Codable, Sendable, CaseIterable, Identifiable {
  case keyID, secretKey, accountID, accountName, region, bucket
  case host, port, security, username, password, privateKey
  /// SMB's shared folder, a folder inside it, and the domain the user belongs to.
  case share, folder, domain

  public var id: String { rawValue }

  /// Hidden while it's typed, and never shown again.
  public var isSecret: Bool {
    switch self {
    case .secretKey, .password, .privateKey: true
    default: false
    }
  }

  /// Part of what signs in, so it isn't shown again once it's saved. The rest only says where files go.
  public var isCredential: Bool {
    switch self {
    case .region, .bucket, .host, .port, .security, .share, .folder: false
    default: true
    }
  }
}

/// How an FTP connection is protected.
public enum FTPSecurity: String, Codable, Sendable, CaseIterable {
  /// Starts plain and switches to TLS before signing in. What most servers offer.
  case explicitTLS
  /// TLS from the first byte, usually on port 990.
  case implicitTLS
  /// The password and files can be read by anyone on the way.
  case none
}

/// A connected service. Only written to disk in a `SecretFile`, encrypted.
public struct CloudAccount: Codable, Sendable, Identifiable, Hashable {
  public var id: UUID
  public var provider: CloudProvider
  public var name: String
  private var values: [String: String]
  /// The SFTP server's key, saved the first time it's seen so an impostor can be told apart later. For WebDAV, the
  /// fingerprint of a certificate that no authority signed, such as a NAS's, once the person said yes to it.
  public var hostKey: String?
  public var added: Date
  /// Files are encrypted on this device before the service gets them, in rclone's format. Its passwords are only ever
  /// written with the rest, encrypted. Connections from before don't have it, and stay as they were.
  public var encryption: CloudEncryption?
  /// An SFTP connection's key in this device's secure hardware, its certificate, the authorities that vouch for its server, and
  /// the server it's reached through. Only ever written with the rest, encrypted. Connections from before don't have it.
  public var ssh: SSHOptions?
  /// The service of a connection whose `provider` is `retired`, with what only it had, which is saved again as it was.
  public private(set) var retired: RetiredService?
  /// For a paired server's connection, of which this device learns no more than this (ServerMirror): whether the server
  /// encrypts its files before the service gets them. Never saved.
  public var isEncryptedOnServer = false

  /// Whether its files are encrypted before the service gets them, on this device or on the paired server whose it is.
  public var isEncrypted: Bool { encryption != nil || isEncryptedOnServer }

  private enum CodingKeys: String, CodingKey {
    case id, provider, name, values, hostKey, added, encryption, ssh
    /// What earlier versions kept of a person's sign-in at Box, OneDrive, Google Drive or Dropbox. Only a retired
    /// connection still has it.
    case signIn
  }

  public init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    id = try container.decode(UUID.self, forKey: .id)
    provider = try container.decode(CloudProvider.self, forKey: .provider)
    name = try container.decode(String.self, forKey: .name)
    values = try container.decode([String: String].self, forKey: .values)
    hostKey = try container.decodeIfPresent(String.self, forKey: .hostKey)
    added = try container.decode(Date.self, forKey: .added)
    encryption = try container.decodeIfPresent(CloudEncryption.self, forKey: .encryption)
    ssh = try container.decodeIfPresent(SSHOptions.self, forKey: .ssh)
    if provider == .retired {
      retired = RetiredService(kind: try container.decode(String.self, forKey: .provider), signIn: try container.decodeIfPresent(SavedValue.self, forKey: .signIn))
    }
  }

  public func encode(to encoder: any Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    try container.encode(id, forKey: .id)
    // A retired connection keeps the name it was saved with, so that the version that saved it can still open it.
    try container.encode(retired?.kind ?? provider.rawValue, forKey: .provider)
    try container.encode(name, forKey: .name)
    try container.encode(values, forKey: .values)
    try container.encodeIfPresent(hostKey, forKey: .hostKey)
    try container.encode(added, forKey: .added)
    try container.encodeIfPresent(encryption, forKey: .encryption)
    try container.encodeIfPresent(ssh, forKey: .ssh)
    try container.encodeIfPresent(retired?.signIn, forKey: .signIn)
  }

  /// One of a paired server's connections to a service this version doesn't work with, as the server sent it. Nil for any
  /// other kind.
  public init?(retired kind: String, id: UUID, name: String, added: Date) {
    guard RetiredService.kinds.contains(kind) else { return nil }
    self.init(id: id, provider: .retired, name: name, added: added)
    retired = RetiredService(kind: kind, signIn: nil)
  }

  public init(
    id: UUID = UUID(), provider: CloudProvider, name: String, values: [CloudField: String] = [:], hostKey: String? = nil, added: Date = .now
  ) {
    self.id = id
    self.provider = provider
    self.name = name
    self.values = Dictionary(uniqueKeysWithValues: values.map { ($0.key.rawValue, $0.value) })
    self.hostKey = hostKey
    self.added = added
  }

  public subscript(field: CloudField) -> String {
    get { (values[field.rawValue] ?? "").trimmingCharacters(in: .whitespacesAndNewlines) }
    set { values[field.rawValue] = newValue }
  }

  /// The first field that's needed but empty.
  public var missingField: CloudField? {
    // A guest share needs no user name.
    if provider == .smb, SMBSecurity(self) == .guest { return [CloudField.host, .share].first { self[$0].isEmpty } }
    if let field = provider.fields.first(where: { self[$0].isEmpty && !provider.isOptional($0) && $0 != .security }) { return field }
    if provider == .sftp, self[.password].isEmpty, self[.privateKey].isEmpty, ssh?.deviceKey == nil { return .password }
    return nil
  }
}

/// A file or folder in cloud storage.
public struct CloudItem: Codable, Sendable, Hashable, Identifiable {
  /// From the connection's top folder, such as "Films/Sintel.mp4". The top folder itself is "".
  public var path: String
  public var isFolder: Bool
  public var size: Int64?
  public var modified: Date?
  /// The service's own identifier, where it has one.
  public var remoteID: String?

  public var id: String { path }
  public var name: String { CloudPath.name(path) }

  public init(path: String, isFolder: Bool, size: Int64? = nil, modified: Date? = nil, remoteID: String? = nil) {
    self.path = path
    self.isFolder = isFolder
    self.size = size
    self.modified = modified
    self.remoteID = remoteID
  }
}

/// How sure it is that a file in the cloud is the one that was sent. A writer knows it once `finish()` has returned.
public enum CloudVerification: String, Codable, Sendable {
  /// The service's own checksum of the file, or of each of its parts, is the one that was worked out while sending, and the
  /// file is as large as what was sent.
  case checked
  /// The service states no checksum that could be compared, but the file there is as large as what was sent.
  case sizeMatches
  /// Nothing could be compared.
  case notChecked

  /// One that a later version knows, and this one doesn't, says nothing.
  public init(from decoder: any Decoder) throws {
    let text = try decoder.singleValueContainer().decode(String.self)
    self = CloudVerification(rawValue: text) ?? .notChecked
  }

  /// What's shown with each file.
  public var title: String {
    switch self {
    case .checked: String(localized: "Checked")
    case .sizeMatches: String(localized: "Size matches")
    case .notChecked: String(localized: "Not checked")
    }
  }

  /// What it means, for help and for VoiceOver and TalkBack.
  public var explanation: String {
    switch self {
    case .checked: String(localized: "The service’s own checksum is the same as the one Swirl worked out while sending.")
    case .sizeMatches: String(localized: "The file there is as large as what was sent, but the service states no checksum to compare.")
    case .notChecked: String(localized: "The service told nothing that could be compared.")
    }
  }
}

/// What's known about a file once it has arrived.
public struct CloudReceipt: Codable, Sendable, Hashable {
  /// Where it is. Another name than the one that was asked for, when that was taken by the time it was finished and the
  /// service could give it another one without sending it again.
  public var path: String
  public var size: Int64
  public var verification: CloudVerification
  /// SHA-256 of everything that was sent, where the writer worked it out: for files sent in one go, and for services that
  /// may state no checksum of their own, when one writer sent all of it. Reading the file back can be compared with it.
  public var sha256: Data?

  public init(path: String, size: Int64, verification: CloudVerification, sha256: Data? = nil) {
    self.path = path
    self.size = size
    self.verification = verification
    self.sha256 = sha256
  }
}

/// Paths in cloud storage: names separated by "/", without one at either end.
public enum CloudPath {
  public static func join(_ folder: String, _ name: String) -> String {
    folder.isEmpty ? name : name.isEmpty ? folder : folder + "/" + name
  }
  public static func name(_ path: String) -> String { path.split(separator: "/").last.map(String.init) ?? "" }
  public static func parent(_ path: String) -> String { path.split(separator: "/").dropLast().joined(separator: "/") }

  /// Whether a name works everywhere. Line breaks would even be read as commands by FTP servers.
  public static func isValidName(_ name: String) -> Bool {
    !name.isEmpty && name != "." && name != ".." && name.utf8.count <= 255 && !name.contains("/")
      && !name.unicodeScalars.contains { $0.value < 32 || $0.value == 127 }
  }

  /// What a file is called on servers that would show it before it's complete. Nobody should take a part for the whole.
  static func unfinished(_ path: String) -> String { path + ".part" }

  /// The names a new file can't have among these: theirs, and those of files still on their way, which end in ".part"
  /// until they're complete.
  public static func taken(_ items: some Sequence<CloudItem>) -> [String] {
    items.flatMap { item in item.isFolder || !item.name.hasSuffix(".part") ? [item.name] : [item.name, String(item.name.dropLast(5))] }
  }

  /// A name that isn't taken: like Finder, a second "Clip.mp4" becomes "Clip 2.mp4".
  public static func available(_ name: String, among taken: some Sequence<String>) -> String {
    let taken = Set(taken.map { $0.lowercased() })
    guard taken.contains(name.lowercased()) else { return name }
    let ext = (name as NSString).pathExtension
    let base = ext.isEmpty ? name : (name as NSString).deletingPathExtension
    var number = 2
    while true {
      let next = ext.isEmpty ? "\(base) \(number)" : "\(base) \(number).\(ext)"
      if !taken.contains(next.lowercased()) { return next }
      number += 1
    }
  }

  /// Whether `available` could have made this name out of the other one, which includes leaving it as it is.
  public static func isAvailable(_ name: String, insteadOf wanted: String) -> Bool {
    guard name.lowercased() != wanted.lowercased() else { return true }
    let ext = (wanted as NSString).pathExtension, end = ext.isEmpty ? "" : "." + ext
    let start = (ext.isEmpty ? wanted : (wanted as NSString).deletingPathExtension) + " "
    guard name.hasPrefix(start), name.hasSuffix(end), name.count > start.count + end.count else { return false }
    return Int(name.dropFirst(start.count).dropLast(end.count)).map { $0 > 1 } ?? false
  }

  /// Escapes everything but the characters no service treats specially.
  static func escape(_ text: String, keepingSlashes: Bool = true) -> String {
    var out = ""
    for byte in text.utf8 {
      switch byte {
      case 0x30...0x39, 0x41...0x5A, 0x61...0x7A, 0x2D, 0x2E, 0x5F, 0x7E: out.unicodeScalars.append(UnicodeScalar(byte))
      case 0x2F where keepingSlashes: out.append("/")
      default: out += String(format: "%%%02X", byte)
      }
    }
    return out
  }
}
