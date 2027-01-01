import Foundation
@testable import CloudStorage

extension CloudFuzz {
  // MARK: Encrypted folders

  /// What a service holds of a folder that Swirl encrypts as rclone does (CryptCipher): names in its listing, sizes, and
  /// files, with keys, settings and plain names of the input's. A listed name that decrypts is a name a folder can have and
  /// encrypts back to one that decrypts the same; a plain name comes back as it went; a size is one an encrypted file can
  /// have, or nothing; and a file that decrypts is exactly what encrypting its contents gives, so nothing in it was changed.
  static func crypt(_ input: Data) throws {
    var bytes = Bytes(input)
    let setup = bytes.byte()
    let names = CloudEncryption.Names.allCases[Int(setup) % CloudEncryption.Names.allCases.count]
    let encoding = setup & 0x10 == 0 ? CloudEncryption.Encoding.base32 : .base64
    let keys = [UInt8](bytes.bytes(CryptCipher.keyLength)) + [UInt8](repeating: 0x5A, count: CryptCipher.keyLength)
    let cipher = CryptCipher(keys: Array(keys.prefix(CryptCipher.keyLength)), names: names, encryptsFolderNames: setup & 0x20 != 0, encoding: encoding)
    for line in String(decoding: bytes.chunk(), as: UTF8.self).split(separator: "\n", omittingEmptySubsequences: false).prefix(32).map(String.init) {
      for isFolder in [false, true] {
        if let plain = cipher.decryptedName(line, isFolder: isFolder) {
          guard CloudPath.isValidName(plain) else { throw Violation("\"\(line)\" decrypted to the name \"\(plain)\"") }
          if !CryptCipher.hasVersion(plain), let again = try? cipher.encryptedName(plain, isFolder: isFolder), cipher.decryptedName(again, isFolder: isFolder) != plain {
            throw Violation("\"\(plain)\" doesn't decrypt the same once encrypted again")
          }
        }
        // Names with a version suffix's shape are left as rclone leaves them, which isn't always a way back.
        if CloudPath.isValidName(line), !CryptCipher.hasVersion(line), let encrypted = try? cipher.encryptedName(line, isFolder: isFolder),
          cipher.decryptedName(encrypted, isFolder: isFolder) != line
        {
          throw Violation("\"\(line)\" doesn't come back once encrypted")
        }
        if let path = cipher.decryptedPath(line, isFolder: isFolder), !path.split(separator: "/").allSatisfy({ CloudPath.isValidName(String($0)) }) {
          throw Violation("\"\(line)\" decrypted to the path \"\(path)\"")
        }
      }
    }
    let size = Int64(bitPattern: UInt64(bytes.uint32()) << 32 | UInt64(bytes.uint32()))
    if let plain = CryptCipher.decryptedSize(size), plain < 0 || CryptCipher.encryptedSize(plain) != size {
      throw Violation("a file of \(size) bytes at the service was taken for one of \(plain)")
    }
    let small = size & ((1 << 50) - 1)
    guard CryptCipher.decryptedSize(CryptCipher.encryptedSize(small)) == small else { throw Violation("\(small) bytes don't come back from their encrypted size") }
    let file = bytes.rest()
    if let plain = cipher.decrypt(file), let nonce = CryptCipher.nonce(fromHeader: file), cipher.encrypt(plain, nonce: nonce) != file {
      throw Violation("a file of \(file.count) bytes decrypted, but isn't what its contents encrypt to")
    }
    let nonce = [UInt8](file.prefix(CryptCipher.nonceSize)) + [UInt8](repeating: 1, count: CryptCipher.nonceSize)
    let made = cipher.encrypt(file, nonce: Array(nonce.prefix(CryptCipher.nonceSize)))
    guard cipher.decrypt(made) == file else { throw Violation("\(file.count) bytes don't come back once encrypted") }
  }

  static var cryptSeeds: [Data] {
    let keys = Data(repeating: 0x11, count: CryptCipher.keyLength)
    let cipher = CryptCipher(keys: [UInt8](keys), names: .standard, encryptsFolderNames: true, encoding: .base32)
    let names = ["film.mp4", "Folder", "a-v2006-01-02-150405-000.txt"].compactMap { try? cipher.encryptedName($0, isFolder: false) }
    var listing = (names + ["film.mp4.bin", "..", "x.bin", "!.", "12.Abc!", "p0e52nreeaj0a5ea7s64m4j72s"]).joined(separator: "\n")
    listing += "\n" + String(repeating: "a", count: 300)
    let file = cipher.encrypt(Data(repeating: 0x42, count: 70_000), nonce: [UInt8](repeating: 3, count: CryptCipher.nonceSize))
    return [
      Data([0]) + keys + FuzzBytes.chunk(Data(listing.utf8)) + Data([0x7F, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF]) + file.prefix(40_000),
      Data([0x11]) + keys + FuzzBytes.chunk(Data("film.mp4\nsub/dir/x".utf8)) + Data([0x80, 0, 0, 0, 0, 0, 0, 0]) + Data("RCLONE\0\0".utf8),
      Data([0x22]) + keys + FuzzBytes.chunk(Data("film.mp4.bin\nfilm-v2006-01-02-150405-000.mp4.bin\n.bin".utf8)) + Data(count: 8),
    ]
  }

  // MARK: SMB

  /// What an SMB server answers, the first byte says which part: a message's header and a field it places, a folder's
  /// listing, NTLM's challenge with its list of values, or SPNEGO around it; and the names of a listing as the share reads
  /// them. Every listed name that's taken is a name a folder can have, and a name goes to the server and back unchanged.
  static func smbAnswer(_ input: Data) throws {
    guard let selector = input.first else { return }
    let rest = Data(input.dropFirst())
    switch selector % 4 {
    case 0:
      guard let header = try? SMBHeader(rest) else { return }
      guard header.flags & SMBHeader.response != 0 else { throw Violation("a request was taken for an answer") }
      let response = SMBResponse(status: header.status, message: rest)
      let reader = response.reader
      if let offset = try? reader.u16(at: 66), let length = try? reader.u32(at: 68),
        let field = try? response.field(offset: Int(offset), length: Int(length), atLeast: SMBHeader.size + 8, most: 65_536)
      {
        // An empty one is nowhere, whatever place the server gives it.
        guard field.count == length, field.count <= 65_536, field.isEmpty || Int(offset) + field.count <= rest.count else { throw Violation("a field of \(field.count) bytes was taken") }
      }
    case 1:
      guard let entries = try? SMBShare.entries(rest) else { return }
      guard entries.count <= 65_536 else { throw Violation("\(entries.count) entries were taken") }
      for entry in entries {
        guard !entry.name.isEmpty, entry.size >= 0 else { throw Violation("an entry \"\(entry.name)\" of \(entry.size) bytes was taken") }
        _ = CloudPath.isValidName(SMBName.decode(entry.name))
      }
    case 2:
      guard let challenge = try? NTLMChallenge(rest) else { return }
      guard challenge.serverChallenge.count == 8, challenge.info.count < 64 else { throw Violation("a challenge with \(challenge.info.count) values was taken") }
      let encoded = NTLM.encode(challenge.info)
      guard let again = try? NTLM.pairs(encoded), again.map(\.id) == challenge.info.map(\.id), again.map(\.value) == challenge.info.map(\.value) else {
        throw Violation("NTLM's values don't read back once written")
      }
      _ = challenge.timestamp
    default:
      if let answer = try? SPNEGO.parse(rest) {
        let again = SPNEGO.response(answer.token ?? Data(), mic: answer.mic)
        guard let read = try? SPNEGO.parse(again), read.token == (answer.token ?? Data()), read.mic == answer.mic else { throw Violation("SPNEGO doesn't read back") }
      }
    }
    // The same bytes as a name that goes to the server.
    let name = String(decoding: rest.prefix(256), as: UTF8.self)
    // Fullwidth forms and pictures of controls are what the mapping writes, so a name that has them of its own can't come back.
    if CloudPath.isValidName(name), !name.unicodeScalars.contains(where: { (0xFF00...0xFFEF).contains($0.value) || (0x2400...0x243F).contains($0.value) }) {
      let sent = SMBName.encode(name)
      guard !sent.unicodeScalars.contains(where: { $0.value < 0x20 || "\\:*?\"<>|".unicodeScalars.contains($0) }), SMBName.decode(sent) == name else {
        throw Violation("\"\(name)\" went to the server as \"\(sent)\"")
      }
    }
  }

  static var smbSeeds: [Data] {
    func le(_ value: Int, _ count: Int) -> [UInt8] { (0..<count).map { UInt8(truncatingIfNeeded: value >> (8 * $0)) } }
    var header: [UInt8] = [0xFE, 0x53, 0x4D, 0x42] + le(64, 2) + le(0, 2) + le(0, 4) + le(14, 2) + le(1, 2) + le(1, 4) + le(0, 4) + le(7, 8)
    header += le(0, 4) + le(5, 4) + le(9, 8) + [UInt8](repeating: 0, count: 16)
    let body = le(9, 2) + le(72, 2) + le(4, 4) + [1, 2, 3, 4]
    func entry(_ name: String, next: Int) -> [UInt8] {
      let raw = [UInt8](SMBText.utf16(name))
      return le(next, 4) + le(0, 4) + [UInt8](repeating: 0, count: 16) + le(0, 8) + [UInt8](repeating: 0, count: 8) + le(1234, 8) + le(1234, 8)
        + le(0x20, 4) + le(raw.count, 4) + raw
    }
    let first = entry("film.mp4", next: 0)
    let listing = entry("film.mp4", next: first.count) + entry(".\u{FF0E}", next: 64 + 4) + entry("a\u{FF3C}b\u{2420}", next: 0)
    let info = NTLM.encode([(2, SMBText.utf16("DOMAIN")), (7, Data(count: 8)), (9, Data(count: 3))])
    var challenge: [UInt8] = [UInt8](NTLM.signature) + le(2, 4) + le(0, 8) + le(0x0080_0000 | 0x0000_0201, 4) + [UInt8](repeating: 0xAB, count: 8) + le(0, 8)
    challenge += le(info.count, 2) + le(info.count, 2) + le(48, 4) + [UInt8](info)
    let spnego = SPNEGO.response(Data(challenge), mic: Data(repeating: 1, count: 16))
    return [Data([0] + header + body), Data([1] + listing), Data([2] + challenge), Data([3]) + spnego, Data([3]) + Data([0xA1, 0x84, 0xFF, 0xFF, 0xFF, 0xFF])]
  }

  // MARK: SSH certificates

  /// An OpenSSH certificate (PROTOCOL.certkeys) as a server or a key file brings it. One that's read reads the same from
  /// the bytes it keeps.
  static func sshCertificate(_ input: Data) throws {
    guard let certificate = try? SSHCertificate(input) else { return }
    guard let again = try? SSHCertificate(certificate.blob), again == certificate else { throw Violation("a certificate doesn't read the same from its own bytes") }
    guard !certificate.publicKey.isEmpty else { throw Violation("a certificate without a key was taken") }
    _ = SSHCertificate.isCertificate(input)
  }

  static var certificateSeeds: [Data] {
    var writer = SSHWriter()
    writer.string("ssh-ed25519-cert-v01@openssh.com")
    writer.string(Data(repeating: 1, count: 32))
    writer.string(Data(repeating: 2, count: 32))
    writer.integer(0)
    writer.integer(7)
    writer.integer(1)
    writer.string("anna@laptop")
    var principals = SSHWriter()
    principals.string("anna")
    principals.string("root")
    writer.string(principals.data)
    writer.integer(0)
    writer.integer(0)
    writer.integer(0x7FFF_FFFF)
    writer.integer(0xFFFF_FFFF)
    var options = SSHWriter()
    options.string("force-command")
    var command = SSHWriter()
    command.string("/bin/true")
    options.string(command.data)
    writer.string(options.data)
    writer.string(Data())
    writer.string(Data())
    var authority = SSHWriter()
    authority.string("ssh-ed25519")
    authority.string(Data(repeating: 3, count: 32))
    writer.string(authority.data)
    var signature = SSHWriter()
    signature.string("ssh-ed25519")
    signature.string(Data(repeating: 4, count: 64))
    writer.string(signature.data)
    return [writer.data, writer.data.prefix(60), Data("ssh-rsa-cert-v01@openssh.com".utf8)]
  }
}
