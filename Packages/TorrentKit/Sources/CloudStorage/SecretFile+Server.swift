#if os(Linux)
import Crypto
import Foundation

/// The third kind of key for the saved passwords (`SecretFile`, `SecretData`), for Swirl Server, which has neither a Secure
/// Enclave nor a Keystore. As there, each file's ML-KEM key is kept wrapped, here with AES-256-GCM under a key of each person's
/// own, derived from the server's: from a key file, from systemd's credentials (sealed by the TPM where there is one), or
/// from a password given at the start. Docs/SERVER.md, "Saved passwords", says what each one protects against.
public struct ServerKeys: KeyWrapper {
  private static let mark = Data("SWK1".utf8)
  private let key: SymmetricKey

  /// - Parameter key: The person's key: 32 bytes from `personKey(from:salt:)`.
  public init(key: Data) throws {
    guard key.count == 32 else { throw CloudError.vaultUnavailable }
    self.key = SymmetricKey(data: key)
  }

  public func wrap(_ key: Data) throws -> Data {
    guard let sealed = try AES.GCM.seal(key, using: self.key, authenticating: Self.mark).combined else { throw CloudError.vaultUnavailable }
    return Self.mark + sealed
  }

  public func unwrap(_ key: Data) throws -> Data {
    guard key.count > Self.mark.count + 28, key.prefix(Self.mark.count) == Self.mark else { throw CloudError.vaultDamaged }
    do {
      return try AES.GCM.open(AES.GCM.SealedBox(combined: key.dropFirst(Self.mark.count)), using: self.key, authenticating: Self.mark)
    } catch {
      throw CloudError.vaultDamaged
    }
  }

  /// One person's key, from the server's and a random salt that's kept with their data: one person's files don't open with
  /// another's key, and the server's own key never reaches their engine.
  public static func personKey(from server: Data, salt: Data) -> Data {
    let derived = HKDF<SHA256>.deriveKey(
      inputKeyMaterial: SymmetricKey(data: server), salt: salt, info: Data("Swirl Server person key".utf8), outputByteCount: 32)
    return derived.withUnsafeBytes { Data($0) }
  }

  /// The server's key from whatever a key file or a credential holds, which may be text: always 32 bytes.
  public static func serverKey(fromFile bytes: Data) -> Data {
    let derived = HKDF<SHA256>.deriveKey(
      inputKeyMaterial: SymmetricKey(data: bytes), salt: Data("Swirl Server".utf8), info: Data("Swirl Server key".utf8), outputByteCount: 32)
    return derived.withUnsafeBytes { Data($0) }
  }

  /// How a password becomes the server's key: scrypt, with at least what OWASP asks for (N = 2^17, r = 8, p = 1), which takes
  /// 128 MB and about a second, so that guessing many passwords takes as long.
  public struct PasswordRecipe: Codable, Sendable, Equatable {
    public var salt: Data
    public var cost: Int
    public var blockSize: Int
    public var parallelism: Int

    public init(salt: Data, cost: Int = 1 << 17, blockSize: Int = 8, parallelism: Int = 1) {
      self.salt = salt
      self.cost = cost
      self.blockSize = blockSize
      self.parallelism = parallelism
    }

    public static func new() -> PasswordRecipe {
      var generator = SystemRandomNumberGenerator()
      return PasswordRecipe(salt: Data((0..<32).map { _ in UInt8.random(in: .min ... .max, using: &generator) }))
    }

    /// A recipe that a damaged or foreign file brings could ask for any amount of memory: only these are used.
    public var isReasonable: Bool {
      salt.count >= 16 && salt.count <= 64 && cost >= 1 << 14 && cost <= 1 << 20 && cost & (cost - 1) == 0 && (1...16).contains(blockSize)
        && parallelism == 1 && cost * blockSize <= 1 << 21  // As much as `Scrypt.derive` takes: 256 MB at most.
    }
  }

  public static func serverKey(password: String, recipe: PasswordRecipe) throws -> Data {
    guard recipe.isReasonable, !password.isEmpty else { throw CloudError.vaultUnavailable }
    let derived = try Scrypt.derive(
      password: Array(password.utf8), salt: Array(recipe.salt), cost: recipe.cost, blockSize: recipe.blockSize, parallelism: recipe.parallelism,
      length: 32)
    return Data(derived)
  }

  /// Shows that a key is the one the files were saved with, without telling anything about it.
  public static func check(for server: Data) -> Data {
    Data(HMAC<SHA256>.authenticationCode(for: Data("Swirl Server key check".utf8), using: SymmetricKey(data: server)))
  }

  public static func isCheck(_ check: Data, for server: Data) -> Bool {
    HMAC<SHA256>.isValidAuthenticationCode(check, authenticating: Data("Swirl Server key check".utf8), using: SymmetricKey(data: server))
  }
}
#endif
