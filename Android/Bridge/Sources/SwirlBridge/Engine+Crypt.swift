import CloudStorage
import Foundation

/// Encrypting a connection's files before they're uploaded, for ConnectionPage.kt. The passwords go into the encrypted
/// store with the rest of the connection, and never come back out in an answer or an event.
extension Engine {
  /// For `cloud.connect`: {encryption: {on, password, salt, names, folderNames, encoding, folder}}. `on` false turns it off.
  /// An empty password keeps the saved one, and with it an empty `salt` keeps the saved second password. Without
  /// `encryption`, a saved connection keeps what it has. Kotlin has made sure that the password was typed twice the same.
  func applyEncryption(_ a: Arguments, to account: inout CloudAccount, saved: CloudAccount?) throws {
    guard let given = a.values["encryption"] as? JSON.Object else { return }
    var draft = EncryptionDraft(saved?.encryption)
    draft.isOn = (given["on"] as? NSNumber)?.boolValue ?? true
    draft.password = given["password"] as? String ?? ""
    draft.repeated = draft.password
    draft.salt = given["salt"] as? String ?? ""
    if let names = (given["names"] as? String).flatMap(CloudEncryption.Names.init(rawValue:)) { draft.names = names }
    if let flag = given["folderNames"] as? NSNumber { draft.encryptsFolderNames = flag.boolValue }
    if let encoding = (given["encoding"] as? String).flatMap(CloudEncryption.Encoding.init(rawValue:)) { draft.encoding = encoding }
    if let folder = given["folder"] as? String { draft.folder = folder }
    if draft.isOn {
      if draft.password.isEmpty, !draft.hasSavedPassword { throw CryptError.noPassword }
      if CloudEncryption(password: "-", folder: draft.folder).folderPath == nil { throw CryptError.invalidFolder }
    }
    account.encryption = draft.encryption
  }
}

extension JSON {
  /// How a connection's files are encrypted, without the passwords: {names, folderNames, encoding, folder, hasSalt}.
  static func encryption(_ account: CloudAccount) -> Any? {
    account.encryption.map { encryption in
      object([
        "names": encryption.names.rawValue, "folderNames": encryption.encryptsFolderNames, "encoding": encryption.encoding.rawValue,
        "folder": encryption.folder, "hasSalt": !encryption.salt.isEmpty,
      ])
    }
  }
}
