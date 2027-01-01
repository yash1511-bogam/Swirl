import Crypto
import Foundation

/// Passkeys for the server's web page (WebAuthn Level 2, Docs/REMOTE.md "Signing in"): what a browser sends when a passkey is
/// made and when it signs in, checked as sections 7.1 and 7.2 say. The server asks for no attestation and trusts none, so a
/// passkey is the key that the person's authenticator made for the server's name, and nothing more is claimed about it.
/// Everything comes from strangers: the readers have limits of their own and never trap, and only the three algorithms in
/// `algorithms` are known.
public enum WebAuthn {
  /// Whom the browser speaks to: `id` is the name the page was reached at, without its port, and `origin` exactly "https://"
  /// and the Host header.
  public struct Party: Sendable, Hashable {
    public var id: String
    public var origin: String

    public init(id: String, origin: String) {
      self.id = id
      self.origin = origin
    }
  }

  /// A passkey as the server keeps it for a web device.
  public struct Passkey: Sendable, Codable, Hashable {
    /// The credential's id, which the browser sends as `rawId` when it signs in.
    public var id: Data
    /// The COSE key exactly as the authenticator wrote it, read again at each sign-in.
    public var publicKey: Data
    public var algorithm: Int
    /// The highest counter seen; 0 for an authenticator that doesn't count, as synced passkeys don't.
    public var signCount: UInt32
    /// How the browser can reach the authenticator ("internal", "hybrid", "usb" …), as hints for `allowCredentials`.
    public var transports: [String]
    public var created: Date

    public init(id: Data, publicKey: Data, algorithm: Int, signCount: UInt32, transports: [String], created: Date) {
      self.id = id
      self.publicKey = publicKey
      self.algorithm = algorithm
      self.signCount = signCount
      self.transports = transports
      self.created = created
    }
  }

  /// ES256, EdDSA (Ed25519) and RS256, in the order the server prefers them: `pubKeyCredParams` names exactly these.
  public static let algorithms: [Int] = [-7, -8, -257]

  /// `invalid`: what came isn't what WebAuthn describes. `wrong`: it is, but a check failed: another challenge, origin or name,
  /// no person present and verified, a signature that isn't right, or a counter that didn't go up. `expired`: there's no
  /// challenge to check against.
  public enum Failure: Error, Sendable, Equatable {
    case invalid, wrong, expired
  }

  static let maximumAttestationObject = 64 * 1024
  /// An RS256 signature of an 8192 bit key; ES256 and Ed25519 ones are much shorter.
  static let maximumSignature = 1024

  /// Checks a new passkey (§7.1) from `navigator.credentials.create()`, for the challenge the server gave out for it, and
  /// gives what's to be kept. The caller makes sure that the challenge is used once, and that no other web device has a
  /// passkey with the same id (step 22).
  public static func register(
    clientDataJSON: Data, attestationObject: Data, transports: [String], challenge: Data, party: Party, now: Date
  ) throws(WebAuthn.Failure) -> Passkey {
    try ClientData.check(clientDataJSON, type: "webauthn.create", challenge: challenge, origin: party.origin)
    guard attestationObject.count <= maximumAttestationObject else { throw .invalid }
    let object = try CBORReader.read(attestationObject)
    guard let format = object["fmt"]?.textValue, case .map(let statement)? = object["attStmt"], let bytes = object["authData"]?.dataValue else {
      throw .invalid
    }
    // Only "none" was asked for. A browser that sends another format anyway gets it taken as "none": its statement has to be
    // a map, and nothing in it is trusted, since there's no maker's certificate the server would believe.
    guard format != "none" || statement.isEmpty else { throw .invalid }
    let data = try AuthenticatorData(bytes)
    try data.check(party)
    guard let credential = data.credential else { throw .invalid }
    let key = try COSEKey(credential.key)
    guard algorithms.contains(key.algorithm) else { throw .invalid }
    return Passkey(
      id: credential.id, publicKey: credential.publicKey, algorithm: key.algorithm, signCount: data.signCount, transports: hints(transports),
      created: now)
  }

  /// Checks a sign-in (§7.2) from `navigator.credentials.get()` with a passkey that the caller found by the credential's id,
  /// and gives the counter to keep for it. `expectedUser` is the user handle of the web device the passkey belongs to.
  public static func signIn(
    clientDataJSON: Data, authenticatorData: Data, signature: Data, userHandle: Data?, expectedUser: Data, challenge: Data, party: Party,
    passkey: Passkey
  ) throws(WebAuthn.Failure) -> UInt32 {
    try ClientData.check(clientDataJSON, type: "webauthn.get", challenge: challenge, origin: party.origin)
    let data = try AuthenticatorData(authenticatorData)
    // A new passkey belongs to making one, never to signing in.
    guard data.credential == nil else { throw .invalid }
    try data.check(party)
    if let userHandle, !isEqual(Array(userHandle), Array(expectedUser)) { throw .wrong }
    guard !signature.isEmpty, signature.count <= maximumSignature else { throw .invalid }
    let key = try COSEKey(passkey.publicKey)
    guard key.algorithm == passkey.algorithm else { throw .invalid }
    guard key.isValidSignature(signature, for: authenticatorData + Data(SHA256.hash(data: clientDataJSON))) else { throw .wrong }
    // A counter that doesn't go up means that two authenticators have the key, unless it never counts at all.
    guard (data.signCount == 0 && passkey.signCount == 0) || data.signCount > passkey.signCount else { throw .wrong }
    return data.signCount
  }

  /// Compares in a time that doesn't depend on where the bytes differ.
  static func isEqual(_ first: [UInt8], _ second: [UInt8]) -> Bool {
    guard first.count == second.count else { return false }
    var difference: UInt8 = 0
    for index in first.indices { difference |= first[index] ^ second[index] }
    return difference == 0
  }

  /// The transports worth keeping from what the browser says: WebAuthn's words, and ones that look like them, each once and
  /// at most eight, so that a stranger's list can't grow what's kept.
  static func hints(_ transports: [String]) -> [String] {
    var kept: [String] = []
    for word in transports where kept.count < 8 && (1...32).contains(word.utf8.count) && !kept.contains(word) {
      let isWord = word.utf8.allSatisfy { byte in
        switch byte {
        case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "0")...UInt8(ascii: "9"), UInt8(ascii: "-"): return true
        default: return false
        }
      }
      if isWord { kept.append(word) }
    }
    return kept
  }
}
