import Foundation

/// Encrypting files on this device before they're uploaded, so that the service sees neither their contents nor their
/// names. It's rclone's crypt format, so rclone reads what Swirl uploads with a crypt remote that has the same passwords
/// and settings, and Swirl reads what rclone uploaded. It's part of a `CloudAccount`, so the passwords are only ever written
/// in the encrypted store with the rest.
public struct CloudEncryption: Codable, Sendable, Hashable {
  /// What happens to names, as rclone's `filename_encryption` says it.
  public enum Names: String, Codable, Sendable, CaseIterable, Identifiable {
    /// Encrypted, so that the service sees neither the names nor anything they have in common. rclone's standard.
    case standard
    /// Only shifted around, which hides them from a glance but not from someone who tries. Names can be longer.
    case obfuscate
    /// Kept as they are, with ".bin" added to files. Only the contents are encrypted.
    case off

    public var id: String { rawValue }

    public var title: String {
      switch self {
      case .standard: String(localized: "Encrypted")
      case .obfuscate: String(localized: "Obfuscated")
      case .off: String(localized: "Not encrypted")
      }
    }

    public var explanation: String {
      switch self {
      case .standard: String(localized: "The service can’t read the names. Names can have up to about 140 characters.")
      case .obfuscate:
        String(localized: "Names are only scrambled, which hides them from a glance but not from someone who tries. They can be as long as usual.")
      case .off: String(localized: "The service sees the names, with “.bin” added to files. Only the contents are encrypted.")
      }
    }
  }

  /// How encrypted names are written, as rclone's `filename_encoding` says it.
  public enum Encoding: String, Codable, Sendable, CaseIterable, Identifiable {
    /// Letters and digits in one case, which every service keeps. rclone's standard.
    case base32
    /// Shorter, so names can be longer, but only for services that tell capital letters from small ones.
    case base64

    public var id: String { rawValue }

    public var title: String {
      switch self {
      case .base32: String(localized: "Base32, for every service")
      case .base64: String(localized: "Base64, for services that tell capital letters apart")
      }
    }
  }

  /// What the keys are made from. Never shown again once it's saved.
  public var password: String
  /// rclone's `password2`, its salt. Empty for rclone's own salt, which rclone also uses when it isn't set.
  public var salt: String
  public var names: Names
  /// rclone's `directory_name_encryption`. Only with names that are encrypted or obfuscated.
  public var encryptsFolderNames: Bool
  public var encoding: Encoding
  /// Where the encrypted files are at the service, from the connection's top folder, like the path of rclone's `remote`.
  /// Empty for the top folder itself.
  public var folder: String

  public init(
    password: String, salt: String = "", names: Names = .standard, encryptsFolderNames: Bool = true, encoding: Encoding = .base32,
    folder: String = ""
  ) {
    self.password = password
    self.salt = salt
    self.names = names
    self.encryptsFolderNames = encryptsFolderNames
    self.encoding = encoding
    self.folder = folder
  }

  private enum CodingKeys: String, CodingKey { case password, salt, names, encryptsFolderNames, encoding, folder }

  /// What a later version adds or leaves out takes its standard.
  public init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    password = try container.decode(String.self, forKey: .password)
    salt = try container.decodeIfPresent(String.self, forKey: .salt) ?? ""
    names = try container.decodeIfPresent(Names.self, forKey: .names) ?? .standard
    encryptsFolderNames = try container.decodeIfPresent(Bool.self, forKey: .encryptsFolderNames) ?? true
    encoding = try container.decodeIfPresent(Encoding.self, forKey: .encoding) ?? .base32
    folder = try container.decodeIfPresent(String.self, forKey: .folder) ?? ""
  }

  /// The folder as a path: without slashes at either end, and nil if one of its names can't be used.
  public var folderPath: String? {
    let parts = folder.split(separator: "/", omittingEmptySubsequences: true).map { $0.trimmingCharacters(in: .whitespaces) }
    guard parts.allSatisfy(CloudPath.isValidName) else { return nil }
    return parts.joined(separator: "/")
  }

  /// The same settings without the passwords, for showing them.
  public var withoutPasswords: CloudEncryption {
    var copy = self
    copy.password = ""
    copy.salt = ""
    return copy
  }

  /// Whether files encrypted with one of these can be read with the other.
  public func readsTheSame(as other: CloudEncryption) -> Bool {
    password == other.password && salt == other.salt && names == other.names && encoding == other.encoding
      && (names == .off || encryptsFolderNames == other.encryptsFolderNames) && folderPath == other.folderPath
  }
}

/// What can go wrong with encryption, in words people understand.
public enum CryptError: Error, Sendable, Equatable, LocalizedError {
  /// The password is empty.
  case noPassword
  /// Files at the service are encrypted with other passwords or settings, or aren't encrypted.
  case wrongPassword
  /// A name that's too long once it's encrypted, for this service.
  case nameTooLong(String)
  /// One of the names of the folder for encrypted files can't be used.
  case invalidFolder

  public var errorDescription: String? {
    switch self {
    case .noPassword: String(localized: "Enter a password for encrypting files.")
    case .wrongPassword:
      String(localized: "Files in this folder can’t be opened with this password. Check the password, the second password and the name settings, or choose another folder for files with this password.")
    case .nameTooLong(let name):
      String(localized: "“\(name)” is too long to be encrypted for this service. Choose a shorter name, or obfuscate names in the connection’s settings.")
    case .invalidFolder: String(localized: "The folder for encrypted files can’t be used. Names can’t be empty, very long or contain special characters.")
    }
  }
}
