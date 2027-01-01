import Foundation
import Glibc
import ServerCore
import ServerWeb
import Synchronization

/// What the web page keeps for one person (Docs/REMOTE.md, "Signing in"): for each web device its passkeys, or its password with
/// the authenticator's secret, and every session by the SHA-256 of its cookie.
struct WebSignIns: Codable, Sendable {
  struct Credentials: Codable, Sendable {
    /// The web device in the person's list of paired devices, and the passkeys' user handle.
    var device: UUID
    var passkeys: [WebAuthn.Passkey]
    var password: PasswordSignIn?
  }

  struct PasswordSignIn: Codable, Sendable {
    /// What the person types to sign in, unique on the server, whatever its case.
    var name: String
    /// scrypt of the password (RFC 7914), with its salt and costs, so that a later version can raise them.
    var salt: Data
    var hash: Data
    var logN: Int
    var r: Int
    var p: Int
    /// The authenticator app's secret.
    var totp: Data
    /// The step of the code that worked last, so that no code works twice.
    var lastStep: Int64?
  }

  struct Session: Codable, Sendable {
    var hash: Data
    var device: UUID
    var created: Date
    var lastUsed: Date
  }

  var devices: [Credentials] = []
  var sessions: [Session] = []
}

/// A person's `WebSignIns` on the disk: `<their data>/Web Sign-ins.json`, readable only by the server's user, with its contents
/// sealed with a key that comes from the key of the saved passwords (`WebSeal`). With `kind = "none"` there's no such key, and
/// they're kept as they are; the next start with a key seals them. A file that can't be opened is put aside as
/// `….unreadable`, and browsers then need a new invitation; one that a newer version wrote is left as it is, and nothing is
/// saved over it.
struct WebSignInFile: Sendable {
  enum Problem: Error {
    case unreadable, newer
  }

  private struct Envelope: Codable {
    var version: Int
    var sealed: Data?
    var plain: WebSignIns?
  }

  static let version = 1
  static let limit = 16 << 20

  let path: String
  /// The key of the saved passwords, or nil with `kind = "none"`.
  let secret: Data?

  init(data folder: String, secret: Data?) {
    path = folder + "/Web Sign-ins.json"
    self.secret = secret
  }

  func load() throws(Problem) -> WebSignIns {
    guard FileManager.default.fileExists(atPath: path) else { return WebSignIns() }
    guard let data = FileManager.default.contents(atPath: path), data.count <= Self.limit else { throw putAside() }
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .secondsSince1970
    guard let envelope = try? decoder.decode(Envelope.self, from: data) else {
      // A newer version may have changed everything but its first member.
      if let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any], let version = object["version"] as? Int, version > Self.version {
        throw Problem.newer
      }
      throw putAside()
    }
    guard envelope.version <= Self.version else { throw Problem.newer }
    _ = chmod(path, 0o600)
    if let sealed = envelope.sealed {
      guard let secret, let opened = try? WebSeal.open(sealed, with: secret), let contents = try? decoder.decode(WebSignIns.self, from: opened) else {
        throw putAside()
      }
      return contents
    }
    guard let plain = envelope.plain else { throw putAside() }
    return plain
  }

  private func putAside() -> Problem {
    let aside = path + ".unreadable"
    unlink(aside)
    rename(path, aside)
    return .unreadable
  }

  /// Written beside it first, readable only by the server's user from the start, and then put in its place.
  func save(_ contents: WebSignIns) throws {
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .secondsSince1970
    encoder.outputFormatting = [.sortedKeys]
    let envelope: Envelope
    if let secret {
      envelope = Envelope(version: Self.version, sealed: try WebSeal.seal(try encoder.encode(contents), with: secret), plain: nil)
    } else {
      envelope = Envelope(version: Self.version, sealed: nil, plain: contents)
    }
    let data = try encoder.encode(envelope)
    let folder = (path as NSString).deletingLastPathComponent
    try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    let temporary = path + ".new"
    unlink(temporary)
    let descriptor = open(temporary, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
    guard descriptor >= 0 else { throw Posix.Failure(what: temporary, code: errno) }
    let written = Posix.writeAll(descriptor, data) && fsync(descriptor) == 0
    close(descriptor)
    guard written, rename(temporary, path) == 0 else {
      let code = errno
      unlink(temporary)
      throw Posix.Failure(what: path, code: code)
    }
  }
}

/// The web devices of every person, which the calls of remote control ask about on their own threads: a web device plays from
/// the web port's own addresses instead of streams through the connection.
final class WebDevices: Sendable {
  private let ids = Mutex<Set<UUID>>([])

  func contains(_ id: UUID) -> Bool { ids.withLock { $0.contains(id) } }
  func insert(_ id: UUID) { ids.withLock { _ = $0.insert(id) } }
  func remove(_ id: UUID) { ids.withLock { _ = $0.remove(id) } }
}
