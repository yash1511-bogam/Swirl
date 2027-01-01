import Crypto
import Foundation

extension WebAuthn {
  /// Authenticator data (WebAuthn §6.1): the hash of the name the passkey is for, the flags, the counter, the new passkey when
  /// one is made, and extensions, with nothing after them.
  struct AuthenticatorData {
    struct Flags: OptionSet {
      let rawValue: UInt8
      static let userPresent = Flags(rawValue: 0x01)
      static let userVerified = Flags(rawValue: 0x04)
      static let backupEligible = Flags(rawValue: 0x08)
      static let backedUp = Flags(rawValue: 0x10)
      static let attestedCredential = Flags(rawValue: 0x40)
      static let extensions = Flags(rawValue: 0x80)
    }

    /// The new passkey, in the data of the ceremony that makes it.
    struct Credential {
      var id: Data
      /// The COSE key's bytes exactly as the authenticator wrote them.
      var publicKey: Data
      var key: CBOR
    }

    static let maximumSize = 64 * 1024
    /// WebAuthn §6.5.1: longer ids are refused, since browsers and authenticators needn't keep them.
    static let maximumCredentialID = 1023

    let rpIDHash: Data
    let flags: Flags
    let signCount: UInt32
    let credential: Credential?

    init(_ data: Data) throws(Failure) {
      let bytes = [UInt8](data)
      guard bytes.count >= 37, bytes.count <= Self.maximumSize else { throw .invalid }
      rpIDHash = Data(bytes[0..<32])
      flags = Flags(rawValue: bytes[32])
      signCount = bytes[33..<37].reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
      // Only a passkey that may be backed up can be (Level 3).
      guard flags.contains(.backupEligible) || !flags.contains(.backedUp) else { throw .invalid }
      var position = 37
      if flags.contains(.attestedCredential) {
        // The maker's AAGUID comes first, which nothing uses, since nothing is attested.
        guard bytes.count - position >= 18 else { throw .invalid }
        let length = Int(bytes[position + 16]) << 8 | Int(bytes[position + 17])
        position += 18
        guard (1...Self.maximumCredentialID).contains(length), bytes.count - position >= length else { throw .invalid }
        let id = Data(bytes[position..<position + length])
        position += length
        var reader = CBORReader(bytes, at: position)
        let key = try reader.value()
        credential = Credential(id: id, publicKey: Data(bytes[position..<reader.position]), key: key)
        position = reader.position
      } else {
        credential = nil
      }
      if flags.contains(.extensions) {
        // Extensions nobody asked for are allowed (WebAuthn §9), so they're only read to know that they're whole.
        var reader = CBORReader(bytes, at: position)
        guard case .map = try reader.value() else { throw .invalid }
        position = reader.position
      }
      guard position == bytes.count else { throw .invalid }
    }

    /// Steps 13 to 15 of §7.1 and 15 to 17 of §7.2: made for this name, with the person there and verified.
    func check(_ party: Party) throws(Failure) {
      guard rpIDHash == Data(SHA256.hash(data: Data(party.id.utf8))) else { throw .wrong }
      guard flags.contains(.userPresent), flags.contains(.userVerified) else { throw .wrong }
    }
  }
}
