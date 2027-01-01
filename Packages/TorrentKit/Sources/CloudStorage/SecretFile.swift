#if os(Android) || os(Linux)
import Crypto
import CryptoExtras
#else
import CryptoKit
#endif
import Foundation

/// Keeps something secret in one encrypted file, such as connections with their keys and passwords.
///
/// Encryption is post-quantum: every save agrees on a fresh key with ML-KEM-1024 (FIPS 203, the
/// strongest level) and encrypts with AES-256-GCM. The private half lives in this device's Secure
/// Enclave, or is wrapped by Android's Keystore, so the file is useless anywhere else. Nothing about a
/// connection, not even its name, is written any other way.
public final class SecretFile<Value: Codable>: Sendable {
  private typealias Envelope = SecretEnvelope

  private let url: URL
  private let keys: any VaultKeys

  public convenience init(url: URL) { self.init(url: url, keys: DeviceKeys()) }

  init(url: URL, keys: any VaultKeys) {
    self.url = url
    self.keys = keys
  }

  /// What was saved, or nil if nothing was yet.
  public func load() throws -> Value? {
    guard FileManager.default.fileExists(atPath: url.path) else { return nil }
    do {
      let envelope = try PropertyListDecoder().decode(Envelope.self, from: Data(contentsOf: url))
      let secret = try keys.open(envelope.encapsulated, with: envelope.key)
      let box = try AES.GCM.SealedBox(combined: envelope.sealed)
      let data = try AES.GCM.open(box, using: Self.key(from: secret, envelope), authenticating: Self.context(envelope))
      return try JSONDecoder().decode(Value.self, from: data)
    } catch {
      throw CloudError.vaultDamaged
    }
  }

  public func delete() throws {
    if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
  }

  public func save(_ value: Value) throws {
    guard let made = try? keys.make() else { throw CloudError.vaultUnavailable }
    var envelope = Envelope(key: made.key, encapsulated: made.encapsulated, sealed: Data())
    let box = try AES.GCM.seal(
      JSONEncoder().encode(value), using: Self.key(from: made.secret, envelope), authenticating: Self.context(envelope))
    guard let combined = box.combined else { throw CloudError.vaultUnavailable }
    envelope.sealed = combined
    let encoder = PropertyListEncoder()
    encoder.outputFormat = .binary
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try encoder.encode(envelope).write(to: url, options: .atomic)
    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
  }

  /// Moves a vault that can't be opened out of the way, so new connections can be saved.
  public func setAside() {
    let old = url.appendingPathExtension("damaged")
    try? FileManager.default.removeItem(at: old)
    try? FileManager.default.moveItem(at: url, to: old)
  }

  private static func context(_ envelope: Envelope) -> Data {
    Data("SwiftTorrent vault \(envelope.version)".utf8) + envelope.key + envelope.encapsulated
  }

  private static func key(from secret: SymmetricKey, _ envelope: Envelope) -> SymmetricKey {
    HKDF<SHA512>.deriveKey(
      inputKeyMaterial: secret, salt: envelope.encapsulated, info: Data("SwiftTorrent AES-256-GCM".utf8), outputByteCount: 32)
  }
}

/// What a `SecretFile` holds.
private struct SecretEnvelope: Codable {
  var version = 1
  /// The private key, wrapped by the Secure Enclave. Only this Mac's can use it.
  var key: Data
  /// What the Secure Enclave needs to work out this file's key.
  var encapsulated: Data
  var sealed: Data
}

/// Where a `SecretFile`'s post-quantum keys come from.
protocol VaultKeys: Sendable {
  func make() throws -> (key: Data, encapsulated: Data, secret: SymmetricKey)
  func open(_ encapsulated: Data, with key: Data) throws -> SymmetricKey
}

#if canImport(Darwin)
/// ML-KEM-1024 in the Secure Enclave. There's no fallback: without one, nothing is saved.
struct DeviceKeys: VaultKeys {
  func make() throws -> (key: Data, encapsulated: Data, secret: SymmetricKey) {
    guard SecureEnclave.isAvailable else { throw CloudError.vaultUnavailable }
    let key = try SecureEnclave.MLKEM1024.PrivateKey()
    let result = try key.publicKey.encapsulate()
    return (key.dataRepresentation, result.encapsulated, result.sharedSecret)
  }

  func open(_ encapsulated: Data, with key: Data) throws -> SymmetricKey {
    try SecureEnclave.MLKEM1024.PrivateKey(dataRepresentation: key).decapsulate(encapsulated)
  }
}
#else
/// Android's Keystore, which the app provides. It holds an AES-256 key in the phone's secure hardware that never
/// leaves it, and wraps other keys with it.
public protocol KeyWrapper: Sendable {
  func wrap(_ key: Data) throws -> Data
  func unwrap(_ key: Data) throws -> Data
}

/// ML-KEM-1024, whose private half is only kept wrapped by the Keystore. There's no fallback: without one, nothing
/// is saved.
public struct DeviceKeys: VaultKeys {
  /// Set once, when the app starts.
  nonisolated(unsafe) public static var wrapper: (any KeyWrapper)?

  func make() throws -> (key: Data, encapsulated: Data, secret: SymmetricKey) {
    guard let wrapper = Self.wrapper else { throw CloudError.vaultUnavailable }
    let key = try MLKEM1024.PrivateKey()
    let result = try key.publicKey.encapsulate()
    return (try wrapper.wrap(key.seedRepresentation), result.encapsulated, result.sharedSecret)
  }

  func open(_ encapsulated: Data, with key: Data) throws -> SymmetricKey {
    guard let wrapper = Self.wrapper else { throw CloudError.vaultUnavailable }
    return try MLKEM1024.PrivateKey(seedRepresentation: wrapper.unwrap(key), publicKey: nil).decapsulate(encapsulated)
  }
}
#endif

/// Encrypts something small the same way as a `SecretFile`, for keeping it among other data.
public enum SecretData {
  private struct Box: Codable {
    var key: Data
    var encapsulated: Data
    var sealed: Data
  }

  public static func seal(_ data: Data) throws -> Data { try seal(data, keys: DeviceKeys()) }
  public static func open(_ data: Data) throws -> Data { try open(data, keys: DeviceKeys()) }

  static func seal(_ data: Data, keys: any VaultKeys) throws -> Data {
    guard let made = try? keys.make(), let sealed = try AES.GCM.seal(data, using: made.secret, authenticating: made.encapsulated).combined else {
      throw CloudError.vaultUnavailable
    }
    return try PropertyListEncoder().encode(Box(key: made.key, encapsulated: made.encapsulated, sealed: sealed))
  }

  static func open(_ data: Data, keys: any VaultKeys) throws -> Data {
    do {
      let box = try PropertyListDecoder().decode(Box.self, from: data)
      return try AES.GCM.open(AES.GCM.SealedBox(combined: box.sealed), using: keys.open(box.encapsulated, with: box.key), authenticating: box.encapsulated)
    } catch {
      throw CloudError.vaultDamaged
    }
  }
}
