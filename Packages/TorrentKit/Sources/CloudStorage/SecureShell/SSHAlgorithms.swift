import Foundation

/// Everything Swirl's own SSH client offers, best first, and why. Nothing outdated is in it: no SHA-1 anywhere, no CBC,
/// no 3DES, RC4 or Blowfish, no DSA, no RSA under 2048 bits, no MACs over the plaintext with short tags, no compression.
/// Docs/ARCHITECTURE.md and Docs/SECURITY-MODEL.md list the same, with the reasons.
enum SSHAlgorithms {
  /// Key exchange. ML-KEM-768 next to X25519 is safe against quantum computers as long as either is (OpenSSH 9.9 and later).
  /// X25519 (RFC 8731) is what every server of the last ten years has, under both names. The NIST curves (RFC 5656) are for
  /// servers that are only allowed those. Finite-field Diffie-Hellman isn't offered: the system has no arithmetic for its large
  /// numbers, and every server that has it has one of these too. sntrup761x25519 isn't either: ML-KEM is the standardized
  /// post-quantum method (FIPS 203), and the system's own implementation of it is used instead of a new one.
  static let keyExchanges = [
    "mlkem768x25519-sha256", "curve25519-sha256", "curve25519-sha256@libssh.org", "ecdh-sha2-nistp256", "ecdh-sha2-nistp384", "ecdh-sha2-nistp521",
  ]

  /// How the server proves its key: Ed25519 (RFC 8709), ECDSA on the NIST curves (RFC 5656), and RSA with SHA-2 (RFC 8332).
  /// RSA with SHA-1 ("ssh-rsa") and DSA aren't taken.
  static let hostKeys = ["ssh-ed25519", "ecdsa-sha2-nistp256", "ecdsa-sha2-nistp384", "ecdsa-sha2-nistp521", "rsa-sha2-512", "rsa-sha2-256"]

  /// Encryption. AES-GCM (RFC 5647, as OpenSSH names it) is first: phones have AES in hardware, and the attack on SSH's packet
  /// numbers (Terrapin) can't touch it. ChaCha20-Poly1305 comes next where the server counts its packets the strict way, which
  /// stops that attack. Elsewhere it comes last: someone on the way could then remove the first message after the keys, which
  /// only says which RSA signatures the server takes, and Swirl never falls back to SHA-1 anyway. AES-CTR with a MAC is for
  /// servers that have neither, such as older Dropbear.
  static func ciphers(isStrict: Bool) -> [String] {
    let sealed = ["aes256-gcm@openssh.com", "aes128-gcm@openssh.com"], counter = ["aes256-ctr", "aes128-ctr"]
    return isStrict ? sealed + ["chacha20-poly1305@openssh.com"] + counter : sealed + counter + ["chacha20-poly1305@openssh.com"]
  }

  /// MACs for AES-CTR: those over the encrypted packet (encrypt-then-MAC) first, then those over the plaintext, which RFC 4253
  /// defines and which Dropbear only has. HMAC-SHA1, MD5 and UMAC-64 aren't offered.
  static let macs = ["hmac-sha2-256-etm@openssh.com", "hmac-sha2-512-etm@openssh.com", "hmac-sha2-256", "hmac-sha2-512"]

  /// Compression would show something of what's inside by how much it shrinks, and is a place where a server's data is
  /// unpacked, so there's none.
  static let compressions = ["none"]

  /// What both offers agree on (RFC 4253 7.1): for each list, the first of the client's that the server has too.
  struct Choice: Equatable {
    var keyExchange: String
    var hostKey: String
    var outCipher: String
    var backCipher: String
    /// Empty for ciphers that protect packets by themselves.
    var outMAC: String
    var backMAC: String

    /// - Parameters:
    ///   - ours: The ten lists of this side's offer.
    ///   - theirs: The server's.
    init(ours: [[String]], theirs: [[String]]) throws {
      guard ours.count >= 8, theirs.count >= 8 else { throw CloudError.noEncryption }
      func choose(_ index: Int) throws -> String {
        guard let name = ours[index].first(where: theirs[index].contains) else { throw CloudError.noEncryption }
        return name
      }
      // The indicators of extensions aren't methods, so they can't be agreed on.
      let indicators: Set = ["ext-info-c", "ext-info-s", "kex-strict-c-v00@openssh.com", "kex-strict-s-v00@openssh.com"]
      guard let agreement = ours[0].first(where: { !indicators.contains($0) && theirs[0].contains($0) }) else { throw CloudError.noEncryption }
      keyExchange = agreement
      hostKey = try choose(1)
      outCipher = try choose(2)
      backCipher = try choose(3)
      outMAC = PacketCipher.isSealed(outCipher) ? "" : try choose(4)
      backMAC = PacketCipher.isSealed(backCipher) ? "" : try choose(5)
      _ = try choose(6)
      _ = try choose(7)
    }
  }

  /// The ten lists of names in a key exchange offer (SSH_MSG_KEXINIT), after its kind and cookie, and whether a guessed packet follows.
  static func lists(of offer: Data) throws -> (lists: [[String]], hasGuess: Bool) {
    guard offer.count > 17 else { throw CloudError.busy }
    var reader = SSHReader(Data(offer.dropFirst(17)))
    let lists = try (0..<10).map { _ in try reader.names() }
    // A server's names are short. Long lists are refused before anything compares them.
    guard lists.allSatisfy({ $0.count <= 128 }) else { throw CloudError.busy }
    let hasGuess = try reader.byte() != 0
    _ = try reader.integer()
    return (lists, hasGuess)
  }
}
