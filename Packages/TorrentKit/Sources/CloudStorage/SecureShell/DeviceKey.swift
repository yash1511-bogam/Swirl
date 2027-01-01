#if os(Android) || os(Linux)
import Crypto
#else
import CryptoKit
import Security
#endif
#if canImport(LocalAuthentication)
import LocalAuthentication
#endif
import Foundation
import Synchronization

/// A key for signing in to SSH servers that's made in this device's secure hardware, whose private half never leaves it:
/// Apple's Secure Enclave, or Android's Keystore, in StrongBox where the phone has one. It's ECDSA on P-256
/// (ecdsa-sha2-nistp256, RFC 5656), the only kind both have. The person adds its public key to the server's authorized_keys.
public struct DeviceKey: Codable, Sendable, Hashable {
  public enum Store: String, Codable, Sendable {
    case secureEnclave
    /// Android's Keystore, in its trusted environment.
    case androidKeystore
    /// Android's Keystore in StrongBox, a chip of its own.
    case androidStrongBox
  }

  /// What has to happen before it signs, as the person chose when it was made. It can't be changed afterwards.
  public enum Protection: String, Codable, Sendable, CaseIterable {
    /// Nothing, so it also signs for uploads in the background, once the device was unlocked after starting.
    case none
    /// A fingerprint, a face, or the device's code or password.
    case presence
    /// Only a fingerprint or a face that's set up now. One that's added later can't use it.
    case biometry
  }

  public let store: Store
  public let protection: Protection
  /// ecdsa-sha2-nistp256 as SSH sends it.
  public let publicKey: Data
  /// The Secure Enclave's own encrypted form of the private key, which only this device's can use, or the Keystore's name for it.
  let handle: Data
  public let comment: String
  public let created: Date

  init(store: Store, protection: Protection, publicKey: Data, handle: Data, comment: String, created: Date = .now) {
    self.store = store
    self.protection = protection
    self.publicKey = publicKey
    self.handle = handle
    self.comment = comment
    self.created = created
  }

  /// The line for the server's authorized_keys.
  public var line: String { "ecdsa-sha2-nistp256 \(publicKey.base64EncodedString())" + (comment.isEmpty ? "" : " \(comment)") }
  /// As OpenSSH shows it.
  public var fingerprint: String { ServerKey.fingerprint(of: publicKey) }
  /// The Keystore's name for it, on Android.
  public var alias: String { String(decoding: handle, as: UTF8.self) }

  /// A key that Android's Keystore made, from what the app hands over.
  /// - Parameters:
  ///   - alias: The Keystore's name for it, "swirl.ssh." and a UUID.
  ///   - publicKey: Its public key as X.509 encodes it (SubjectPublicKeyInfo), which is all that Kotlin can give.
  public init(alias: String, publicKey: Data, isStrongBox: Bool, protection: Protection, comment: String) throws {
    guard alias.hasPrefix("swirl.ssh."), alias.utf8.count <= 128, publicKey.count <= 1_024,
      let key = try? P256.Signing.PublicKey(derRepresentation: publicKey)
    else { throw CloudError.deviceKeyMissing }
    self.init(
      store: isStrongBox ? .androidStrongBox : .androidKeystore, protection: protection, publicKey: Self.blob(key), handle: Data(alias.utf8),
      comment: String(comment.prefix(128)))
  }

  static func blob(_ key: P256.Signing.PublicKey) -> Data {
    var writer = SSHWriter()
    writer.string("ecdsa-sha2-nistp256")
    writer.string("nistp256")
    writer.string(key.x963Representation)
    return writer.data
  }

  private var point: P256.Signing.PublicKey? {
    var reader = SSHReader(publicKey)
    guard (try? reader.text()) == "ecdsa-sha2-nistp256", (try? reader.text()) == "nistp256", let point = try? reader.string(), reader.isAtEnd else { return nil }
    return try? P256.Signing.PublicKey(x963Representation: point)
  }

  #if !os(Android) && !os(Linux)
  /// Whether this device has a Secure Enclave. Simulators, and Macs without Apple silicon or a T2 chip, don't.
  public static var canMake: Bool { SecureEnclave.isAvailable }

  /// Makes a key in the Secure Enclave. It can only ever be used on this device.
  public static func make(protection: Protection, comment: String) throws -> DeviceKey {
    let flags: SecAccessControlCreateFlags =
      switch protection {
      case .none: [.privateKeyUsage]
      case .presence: [.privateKeyUsage, .userPresence]
      case .biometry: [.privateKeyUsage, .biometryCurrentSet]
      }
    // One that asks nobody also works while the device is locked, after its first unlock, for uploads in the background.
    let when = protection == .none ? kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly : kSecAttrAccessibleWhenUnlockedThisDeviceOnly
    guard SecureEnclave.isAvailable, let access = SecAccessControlCreateWithFlags(nil, when, flags, nil) else { throw CloudError.deviceKeyMissing }
    let key: SecureEnclave.P256.Signing.PrivateKey
    do { key = try SecureEnclave.P256.Signing.PrivateKey(accessControl: access) } catch { throw CloudError.deviceKeyMissing }
    return DeviceKey(
      store: .secureEnclave, protection: protection, publicKey: blob(key.publicKey), handle: key.dataRepresentation, comment: String(comment.prefix(128)))
  }
  #endif

  /// Signs where the key is kept, and returns the signature as SSH sends it. The system may ask the person first.
  /// - Parameter server: Named in the system's question.
  func sign(_ data: Data, for server: String, signer: DeviceKeySigner = .shared) async throws -> Data {
    guard let point else { throw CloudError.deviceKeyMissing }
    let raw: Data
    switch store {
    case .secureEnclave:
      #if !os(Android) && !os(Linux)
      raw = try await Self.enclaveSignature(handle, data, reason: String(localized: "Sign in to “\(server)”"))
      #else
      throw CloudError.deviceKeyMissing
      #endif
    case .androidKeystore, .androidStrongBox:
      let der = try await signer.sign(DeviceKeySigner.Request(id: UUID(), alias: alias, data: data, server: server, asks: protection != .none))
      guard let signature = try? P256.Signing.ECDSASignature(derRepresentation: der) else { throw CloudError.deviceKeyLocked }
      raw = signature.rawRepresentation
    }
    // Checked here, so a store that answers with something else is noticed now, not as a refusal from the server.
    guard raw.count == 64, let signature = try? P256.Signing.ECDSASignature(rawRepresentation: raw), point.isValidSignature(signature, for: data) else {
      throw CloudError.deviceKeyLocked
    }
    var numbers = SSHWriter()
    numbers.number(Data(raw.prefix(32)))
    numbers.number(Data(raw.suffix(32)))
    var writer = SSHWriter()
    writer.string("ecdsa-sha2-nistp256")
    writer.string(numbers.data)
    return writer.data
  }

  #if !os(Android) && !os(Linux)
  private static func enclaveSignature(_ handle: Data, _ data: Data, reason: String) async throws -> Data {
    try await withCheckedThrowingContinuation { continuation in
      // The system may show Touch ID, Face ID or the password first, and the thread waits for the person meanwhile.
      DispatchQueue.global(qos: .userInitiated).async {
        let key: SecureEnclave.P256.Signing.PrivateKey
        #if canImport(LocalAuthentication)
        let context = LAContext()
        context.localizedReason = reason
        // A key of another device's, or one made before the device was reset, opens nowhere.
        do { key = try SecureEnclave.P256.Signing.PrivateKey(dataRepresentation: handle, authenticationContext: context) } catch {
          return continuation.resume(throwing: CloudError.deviceKeyMissing)
        }
        #else
        do { key = try SecureEnclave.P256.Signing.PrivateKey(dataRepresentation: handle) } catch { return continuation.resume(throwing: CloudError.deviceKeyMissing) }
        #endif
        do { continuation.resume(returning: try key.signature(for: data).rawRepresentation) } catch { continuation.resume(throwing: CloudError.deviceKeyLocked) }
      }
    }
  }
  #endif
}

/// Signs with keys in Android's Keystore, which only the app's Kotlin side can use: the bridge hands each request to the app
/// (`ssh.sign`) and its answer back (`ssh.signed`). Where the key wants it, the person confirms first, with a fingerprint, the
/// face or the screen lock, which only works while Swirl is on the screen.
public final class DeviceKeySigner: Sendable {
  public static let shared = DeviceKeySigner()

  public struct Request: Sendable, Identifiable {
    public let id: UUID
    public let alias: String
    /// What's signed, with SHA-256.
    public let data: Data
    /// The server, for the words of the question.
    public let server: String
    /// Whether the person has to confirm it.
    public let asks: Bool
  }

  private let waiting = Waiting<Data>()
  private let handler = Mutex<(@Sendable (Request) -> Void)?>(nil)
  /// Stands in for the app, in tests.
  private let automatic: (@Sendable (Request) async -> Data?)?

  init(signing automatic: (@Sendable (Request) async -> Data?)? = nil) { self.automatic = automatic }

  /// Called for each request, which `finish` answers.
  public func onRequest(_ handler: @escaping @Sendable (Request) -> Void) { self.handler.withLock { $0 = handler } }

  /// The app's answer: the signature, DER as Java makes it, or nil when it couldn't sign.
  public func finish(_ id: UUID, signature: Data?) { waiting.finish(id, signature.flatMap { $0.count <= 256 ? $0 : nil }) }

  func sign(_ request: Request) async throws -> Data {
    if let automatic {
      guard let signature = await automatic(request) else { throw CloudError.deviceKeyLocked }
      return signature
    }
    guard let handler = handler.withLock({ $0 }) else { throw CloudError.deviceKeyMissing }
    // Enough for a person to find their phone and touch it. A key that asks nobody answers at once.
    let answer = await waiting.wait(request.id, within: request.asks ? .seconds(120) : .seconds(20)) { handler(request) }
    guard let answer else { throw CloudError.deviceKeyLocked }
    return answer
  }
}
