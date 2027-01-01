import CloudStorage
import Foundation

/// What a connection form shows of encrypting files before they're uploaded, and what it saves. Saved passwords aren't
/// shown again: their fields start empty, and only replace what's saved when they're filled in.
struct EncryptionDraft: Equatable {
  var isOn = false
  var password = ""
  /// The password once more, so that a typing mistake doesn't lock the files away.
  var repeated = ""
  var salt = ""
  var names = CloudEncryption.Names.standard
  var encryptsFolderNames = true
  var encoding = CloudEncryption.Encoding.base32
  var folder = ""
  /// What the saved connection has.
  let saved: CloudEncryption?
  /// A paired server's connection, whose passwords the server keeps and never sends: they're there, but not here.
  private(set) var isKeptOnServer = false

  init(_ saved: CloudEncryption? = nil) {
    self.saved = saved
    guard let saved else { return }
    isOn = true
    names = saved.names
    encryptsFolderNames = saved.encryptsFolderNames
    encoding = saved.encoding
    folder = saved.folder
  }

  /// How a paired server's connection encrypts its files, as its state says without the passwords (ServerMirror+Connections.swift).
  init(server settings: CloudEncryption) {
    self.init(settings)
    isKeptOnServer = true
  }

  /// Whether a password is saved, so that the fields can be left empty.
  var hasSavedPassword: Bool { isKeptOnServer || !(saved?.password.isEmpty ?? true) }

  /// What has to change before it can be saved, in words. Nil when it can be.
  var problem: String? {
    guard isOn else { return nil }
    if password.isEmpty, !hasSavedPassword { return CryptError.noPassword.localizedDescription }
    if !password.isEmpty, password != repeated { return String(localized: "The two passwords aren’t the same.") }
    if CloudEncryption(password: "-", folder: folder).folderPath == nil { return CryptError.invalidFolder.localizedDescription }
    return nil
  }

  /// What's saved with the connection. A new password comes with its own second password, which may be none; with the saved
  /// password, an empty second one keeps what's saved.
  var encryption: CloudEncryption? {
    guard isOn else { return nil }
    let isNew = !password.isEmpty
    return CloudEncryption(
      password: isNew ? password : saved?.password ?? "", salt: isNew || !salt.isEmpty ? salt : saved?.salt ?? "", names: names,
      encryptsFolderNames: encryptsFolderNames, encoding: encoding, folder: folder)
  }

  /// Files that are there already can only be read with what they were encrypted with.
  var changesHowFilesAreRead: Bool {
    guard let saved, let encryption else { return false }
    return !saved.readsTheSame(as: encryption)
  }

  /// Forgets what was typed, once it's saved.
  mutating func clearTyped() {
    password = ""
    repeated = ""
    salt = ""
  }

  static var warning: String {
    String(localized: "Nobody can open these files without the password, not even Swirl’s makers. If it’s lost, so are the files. rclone opens them with a crypt remote that has the same passwords and settings.")
  }

  static var visibility: String {
    String(localized: "The service still sees how large the files are, how many there are, and how folders are nested.")
  }

  static var changeWarning: String {
    String(localized: "Files that are there already can only be opened with the passwords and settings they were encrypted with. Swirl checks this before it saves.")
  }
}
