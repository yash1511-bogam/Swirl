import Foundation

/// How an SMB connection is protected. Whatever is chosen, Swirl never signs in with LM or NTLMv1.
public enum SMBSecurity: String, Codable, Sendable, CaseIterable {
  /// Everything is signed, and encrypted too when the server can (SMB 3).
  case automatic
  /// Only servers that encrypt everything (SMB 3) are used.
  case encrypted
  /// A shared folder that's open to everyone. Nothing can be signed or encrypted, because there's no key to do it with.
  case guest

  /// What a connection asks for. Those saved before, or with a choice of a later version, are automatic.
  public init(_ account: CloudAccount) { self = SMBSecurity(rawValue: account[.security]) ?? .automatic }
}

/// Where an SMB connection goes, and who signs in.
struct SMBTarget: Sendable {
  var host: String
  var port: UInt16
  var share: String
  /// The connection's top folder inside the share, as the server names it.
  var folder: [String]
  var user: String
  var domain: String
  var password: String
  var security: SMBSecurity

  /// Takes the server as people write it: "nas.local", "nas.local:4450", "smb://nas.local/Films", "\\NAS" or "[fe80::1]".
  init(_ account: CloudAccount) throws {
    var text = account[.host]
    for prefix in ["smb://", "cifs://", "\\\\", "//"] where text.lowercased().hasPrefix(prefix) {
      text = String(text.dropFirst(prefix.count))
      break
    }
    var name = String(text[..<(text.firstIndex { $0 == "/" || $0 == "\\" } ?? text.endIndex)])
    if let at = name.lastIndex(of: "@") { name = String(name[name.index(after: at)...]) }
    var port: UInt16?
    if name.hasPrefix("["), let close = name.firstIndex(of: "]") {
      let rest = name[name.index(after: close)...]
      if rest.hasPrefix(":") { port = UInt16(rest.dropFirst()) }
      name = String(name[name.index(after: name.startIndex)..<close])
    } else if name.filter({ $0 == ":" }).count == 1, let colon = name.firstIndex(of: ":") {
      port = UInt16(name[name.index(after: colon)...])
      name = String(name[..<colon])
    }
    guard !name.isEmpty, name.utf8.count <= 253, !name.contains(where: { $0.isWhitespace || $0.isNewline }) else {
      throw CloudError.hostNotFound(account[.host])
    }
    host = name
    self.port = UInt16(account[.port]) ?? port ?? 445
    guard self.port != 0 else { throw CloudError.refused(name) }

    share = account[.share].trimmingCharacters(in: CharacterSet(charactersIn: "/\\"))
    guard !share.isEmpty, share.count <= 80, !share.unicodeScalars.contains(where: { $0.value < 32 || "/\\:*?\"<>|".unicodeScalars.contains($0) }) else {
      throw CloudError.invalidName
    }
    folder = try account[.folder].split(whereSeparator: { $0 == "/" || $0 == "\\" }).map { try SMBName.checked(String($0)) }

    security = SMBSecurity(account)
    user = account[.username]
    domain = account[.domain]
    password = account[.password]
    // "DOMAIN\user" says both at once. "user@domain" goes as it is, which servers understand.
    if domain.isEmpty, let slash = user.firstIndex(of: "\\") {
      domain = String(user[..<slash])
      user = String(user[user.index(after: slash)...])
    }
  }
}

/// What SMB has to say in its own words.
enum SMBWords {
  static func noShare(_ name: String) -> String { String(localized: "There’s no shared folder named “\(name)” on this server.") }
  static func notDisk(_ name: String) -> String { String(localized: "“\(name)” on this server isn’t a shared folder for files.") }
  static var smb1: String {
    String(localized: "This server only speaks SMB 1, which is old and unsafe. Turn on SMB 2 or 3 in its settings.")
  }
  static var badSignature: String {
    String(localized: "The server’s answer wasn’t signed correctly, so Swirl stopped. Someone on the network may be tampering with it.")
  }
  static var onlyGuest: String {
    String(localized: "The server let Swirl in only as a guest, without the user name and password, so nothing could be signed. Check them, or choose Guest if the shared folder is open to everyone.")
  }
  static var guestNeedsSigning: String {
    String(localized: "This server only allows signed connections, which a guest can’t have. Sign in with a user name and password.")
  }
  static var passwordExpired: String {
    String(localized: "The password of this account has expired. Change it on the server, then enter the new one.")
  }
  static var accountBlocked: String {
    String(localized: "This account is turned off, locked or not allowed to sign in from here. Check it on the server.")
  }
  static func notEmpty(_ name: String) -> String { String(localized: "The folder “\(name)” isn’t empty.") }
  static func failed(_ code: String) -> String { String(localized: "The server answered with error \(code).") }
  static var malformed: String { String(localized: "The server’s answer doesn’t follow the SMB protocol.") }
  static var dfs: String { String(localized: "This shared folder is a link to another server (DFS), which Swirl doesn’t follow.") }
}

extension SMBError {
  /// In the cloud's words, for something called `name`.
  func cloud(_ name: String) -> CloudError {
    switch self {
    case .malformed: .server(SMBWords.malformed)
    case .status(let code): SMBStatus.error(code, name)
    }
  }
}
