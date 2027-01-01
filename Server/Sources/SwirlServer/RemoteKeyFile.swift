import Foundation
import Glibc
import OSLog
import RemoteKit
import ServerCore

/// Remote control's own key, which paired devices pin (Docs/REMOTE.md, "TLS"): a P-256 key kept with the server's other secrets in
/// `<data>/keys/remote.key`, sealed with the server's key (`[keys] kind`), so that a copy of the folder without it gives nothing
/// away. With `kind = "none"` there's no such key, and it's kept as it is, readable only by the server's user. A new key means
/// that every device pairs again, so a key that can't be opened is never replaced by itself.
enum RemoteKeyFile {
  private struct Contents: Codable {
    var version: Int
    /// The key, sealed with the server's key.
    var sealed: Data?
    /// The key as it is, without a server's key.
    var plain: Data?
  }

  private static let log = Logger(subsystem: "Swirl", category: "Remote")

  static func path(_ settings: ServerSettings) -> String { settings.keyFolder + "/remote.key" }

  /// The key, made the first time.
  /// - Parameter serverKey: The key of the saved passwords, or nil with `kind = "none"`.
  static func load(_ settings: ServerSettings, serverKey: Data?) throws -> SoftwareKey {
    let path = Self.path(settings)
    guard FileManager.default.fileExists(atPath: path) else {
      let key = SoftwareKey()
      try save(key, to: path, folder: settings.keyFolder, serverKey: serverKey)
      log.notice("Made remote control's key: devices pair with it from now on")
      return key
    }
    let contents: Contents
    do {
      let data = try Data(contentsOf: URL(filePath: path))
      guard data.count <= 4096 else { throw ServerKey.Problem(description: "\(path) is too large to be remote control's key.") }
      contents = try JSONDecoder().decode(Contents.self, from: data)
    } catch let problem as ServerKey.Problem {
      throw problem
    } catch {
      throw ServerKey.Problem(description: "\(path) is damaged. Restore it from a backup, or delete it for a new key: every device then pairs again.")
    }
    guard contents.version == 1 else { throw ServerKey.Problem(description: "\(path) was made by a newer Swirl Server, which it needs.") }
    // Nobody else may read it, whatever made it.
    _ = chmod(path, 0o600)
    if let sealed = contents.sealed {
      guard let serverKey else {
        throw ServerKey.Problem(
          description: "Remote control's key in \(path) is sealed with the key of the saved passwords, which kind = \"none\" doesn't have. Use the kind it was made with again.")
      }
      do {
        return try SoftwareKey(sealed: sealed, with: serverKey)
      } catch {
        throw ServerKey.Problem(
          description: "Remote control's key in \(path) was sealed with another key. Use the key of the saved passwords it was made with, or delete the file for a new one: every device then pairs again.")
      }
    }
    guard let plain = contents.plain, let key = try? SoftwareKey(rawRepresentation: plain) else {
      throw ServerKey.Problem(description: "\(path) is damaged. Restore it from a backup, or delete it for a new key: every device then pairs again.")
    }
    // A server that has a key now seals it, so that it's no longer there as it is.
    if let serverKey {
      try save(key, to: path, folder: settings.keyFolder, serverKey: serverKey)
      log.notice("Sealed remote control's key with the key of the saved passwords")
    }
    return key
  }

  private static func save(_ key: SoftwareKey, to path: String, folder: String, serverKey: Data?) throws {
    try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    let contents = Contents(version: 1, sealed: try serverKey.map { try key.sealed(with: $0) }, plain: serverKey == nil ? key.rawRepresentation : nil)
    let data = try JSONEncoder().encode(contents)
    // Written beside it first, readable only by the server's user from the start, and then put in place.
    let temporary = path + ".new"
    unlink(temporary)
    let descriptor = open(temporary, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
    guard descriptor >= 0 else { throw ServerKey.Problem(description: "\(temporary): \(String(cString: strerror(errno)))") }
    let written = Posix.writeAll(descriptor, data) && fsync(descriptor) == 0
    close(descriptor)
    guard written, rename(temporary, path) == 0 else {
      unlink(temporary)
      throw ServerKey.Problem(description: "Remote control's key can't be saved in \(path).")
    }
  }
}
