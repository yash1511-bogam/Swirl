#if canImport(Security)
import Foundation
import Security

public enum RemoteIdentityError: Error, Sendable, Hashable {
  /// The keychain refused, with this status.
  case keychain(Int32)
  /// A key that isn't P-256.
  case unusableKey
}

/// This device's key for remote control, with the certificate that carries it through TLS. The private key is made in the
/// keychain and never leaves it: in the Secure Enclave where there is one, and otherwise readable only by this app on this
/// device after its first unlock, so a server keeps working while the Mac is locked.
public final class RemoteIdentity: @unchecked Sendable {
  public static let defaultLabel = "app.bitrig.swirl.remote"

  /// The SHA-256 of its SubjectPublicKeyInfo, which the other side pins.
  public let key: Data
  // Both are immutable, and Security allows them on any thread.
  let identity: SecIdentity
  let certificate: SecCertificate

  private init(_ identity: SecIdentity) throws {
    var certificate: SecCertificate?
    let status = SecIdentityCopyCertificate(identity, &certificate)
    guard status == errSecSuccess, let certificate else { throw RemoteIdentityError.keychain(status) }
    guard let key = Self.fingerprint(of: certificate) else { throw RemoteIdentityError.unusableKey }
    self.identity = identity
    self.certificate = certificate
    self.key = key
  }

  /// The identity with this label, which is made the first time.
  public static func load(label: String = defaultLabel) throws -> RemoteIdentity {
    var last: any Error = RemoteIdentityError.keychain(errSecItemNotFound)
    for place in Place.allCases {
      do {
        return try find(label, in: place)
      } catch RemoteIdentityError.keychain(let status) where status == errSecItemNotFound || status == errSecMissingEntitlement {
        continue
      } catch {
        // There is one, but it can't be read now, such as before the first unlock: a new key would cost every pairing.
        throw error
      }
    }
    for (place, isInEnclave) in [(Place.dataProtection, true), (.dataProtection, false), (.file, false)] {
      #if !os(macOS)
      // Only the Mac has a keychain in a file.
      if place == .file { continue }
      #endif
      do {
        return try make(label, in: place, inEnclave: isInEnclave)
      } catch {
        last = error
        remove(label, from: place)
      }
    }
    throw last
  }

  /// Forgets the key: devices have to pair again, with the new one that `load` makes next.
  public static func remove(label: String = defaultLabel) {
    for place in Place.allCases { remove(label, from: place) }
  }

  /// Where the keychain keeps it. The data protection keychain needs the app's entitlements; a Mac app without them has the
  /// keychain in the user's file.
  private enum Place: CaseIterable {
    case dataProtection, file
  }

  private static func base(_ place: Place) -> [String: Any] {
    place == .dataProtection ? [kSecUseDataProtectionKeychain as String: true] : [:]
  }

  private static func find(_ label: String, in place: Place) throws -> RemoteIdentity {
    #if os(macOS)
    if place == .file { return try findInFile(label) }
    #endif
    var query = base(place)
    query[kSecClass as String] = kSecClassIdentity
    query[kSecAttrLabel as String] = label
    query[kSecReturnRef as String] = true
    query[kSecMatchLimit as String] = kSecMatchLimitOne
    var item: CFTypeRef?
    let status = SecItemCopyMatching(query as CFDictionary, &item)
    guard status == errSecSuccess, let item, CFGetTypeID(item) == SecIdentityGetTypeID() else { throw RemoteIdentityError.keychain(status) }
    return try RemoteIdentity(item as! SecIdentity)
  }

  #if os(macOS)
  /// The Mac's keychain in a file doesn't look at the label of identities and certificates: it would answer with any that's
  /// there, such as a developer's. Keys are found by their tag, so the identity is the one whose certificate has our key.
  private static func findInFile(_ label: String) throws -> RemoteIdentity {
    var query: [String: Any] = [
      kSecClass as String: kSecClassKey, kSecAttrKeyClass as String: kSecAttrKeyClassPrivate, kSecAttrApplicationTag as String: Data(label.utf8),
      kSecReturnRef as String: true, kSecMatchLimit as String: kSecMatchLimitOne,
    ]
    var item: CFTypeRef?
    var status = SecItemCopyMatching(query as CFDictionary, &item)
    guard status == errSecSuccess, let item, CFGetTypeID(item) == SecKeyGetTypeID() else {
      throw RemoteIdentityError.keychain(status == errSecSuccess ? errSecItemNotFound : status)
    }
    guard let publicKey = SecKeyCopyPublicKey(item as! SecKey), let point = SecKeyCopyExternalRepresentation(publicKey, nil) as Data?,
      let wanted = RemoteCertificate.fingerprint(x963: point)
    else { throw RemoteIdentityError.unusableKey }
    query = [kSecClass as String: kSecClassIdentity, kSecReturnRef as String: true, kSecMatchLimit as String: kSecMatchLimitAll]
    var items: CFTypeRef?
    status = SecItemCopyMatching(query as CFDictionary, &items)
    guard status == errSecSuccess else { throw RemoteIdentityError.keychain(status) }
    for each in items as? [AnyObject] ?? [] where CFGetTypeID(each) == SecIdentityGetTypeID() {
      if let found = try? RemoteIdentity(each as! SecIdentity), found.key == wanted { return found }
    }
    throw RemoteIdentityError.keychain(errSecItemNotFound)
  }
  #endif

  private static func make(_ label: String, in place: Place, inEnclave: Bool) throws -> RemoteIdentity {
    // A key without its certificate, from a first time that didn't get to its end, would be found instead of the new one.
    remove(label, from: place)
    var error: Unmanaged<CFError>?
    var privateAttributes: [String: Any] = [
      kSecAttrIsPermanent as String: true, kSecAttrApplicationTag as String: Data(label.utf8), kSecAttrLabel as String: label,
    ]
    var attributes = base(place)
    attributes[kSecAttrKeyType as String] = kSecAttrKeyTypeECSECPrimeRandom
    attributes[kSecAttrKeySizeInBits as String] = 256
    if inEnclave {
      guard let access = SecAccessControlCreateWithFlags(nil, kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly, .privateKeyUsage, &error) else {
        throw failure(error)
      }
      privateAttributes[kSecAttrAccessControl as String] = access
      attributes[kSecAttrTokenID as String] = kSecAttrTokenIDSecureEnclave
    } else if place == .dataProtection {
      privateAttributes[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
    }
    attributes[kSecPrivateKeyAttrs as String] = privateAttributes
    guard let privateKey = SecKeyCreateRandomKey(attributes as CFDictionary, &error) else { throw failure(error) }
    guard let publicKey = SecKeyCopyPublicKey(privateKey), let point = SecKeyCopyExternalRepresentation(publicKey, &error) as Data? else {
      throw failure(error)
    }
    let der = try RemoteCertificate.make(x963: point) { tbs in
      var signingError: Unmanaged<CFError>?
      guard let signature = SecKeyCreateSignature(privateKey, .ecdsaSignatureMessageX962SHA256, tbs as CFData, &signingError) as Data? else {
        throw failure(signingError)
      }
      return signature
    }
    guard let certificate = SecCertificateCreateWithData(nil, der as CFData) else { throw RemoteIdentityError.unusableKey }
    var add = base(place)
    add[kSecClass as String] = kSecClassCertificate
    add[kSecValueRef as String] = certificate
    add[kSecAttrLabel as String] = label
    if place == .dataProtection { add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly }
    let status = SecItemAdd(add as CFDictionary, nil)
    guard status == errSecSuccess || status == errSecDuplicateItem else { throw RemoteIdentityError.keychain(status) }
    // The keychain pairs the certificate with its key by the key's hash, which makes the identity.
    return try find(label, in: place)
  }

  private static func remove(_ label: String, from place: Place) {
    #if os(macOS)
    // While its key is still there to tell which certificate it is.
    if place == .file, let own = try? findInFile(label) { SecItemDelete([kSecValueRef as String: own.certificate] as CFDictionary) }
    #endif
    var key = base(place)
    key[kSecClass as String] = kSecClassKey
    key[kSecAttrApplicationTag as String] = Data(label.utf8)
    SecItemDelete(key as CFDictionary)
    var certificate = base(place)
    certificate[kSecClass as String] = kSecClassCertificate
    certificate[kSecAttrLabel as String] = label
    SecItemDelete(certificate as CFDictionary)
  }

  private static func failure(_ error: Unmanaged<CFError>?) -> any Error {
    error.map { $0.takeRetainedValue() as any Error } ?? RemoteIdentityError.keychain(errSecParam)
  }

  /// What's pinned of a certificate's key, for P-256 only.
  static func fingerprint(of certificate: SecCertificate) -> Data? {
    guard let key = SecCertificateCopyKey(certificate), let point = SecKeyCopyExternalRepresentation(key, nil) as Data? else { return nil }
    return RemoteCertificate.fingerprint(x963: point)
  }
}
#endif
