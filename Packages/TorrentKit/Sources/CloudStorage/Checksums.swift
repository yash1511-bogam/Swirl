#if os(Android) || os(Linux)
import Crypto
import CryptoExtras
#else
import CryptoKit
#endif
import Foundation

/// The checksums that services state for their files. Each is worked out while the bytes go past, so nothing has to be
/// read a second time to compare it.
enum Checksum: String, Codable, Sendable, CaseIterable {
  case md5, sha1, sha256, crc32, crc32c

  /// How many bytes it has.
  var size: Int {
    switch self {
    case .md5: 16
    case .sha1: 20
    case .sha256: 32
    case .crc32, .crc32c: 4
    }
  }

  /// Whether one of a whole file that was interrupted can go on later. MD5, SHA-1 and SHA-256 can with Swirl's own
  /// (`ResumableDigest`), where a part ended at the end of one of their blocks.
  var canContinue: Bool { self == .crc32 || self == .crc32c || ResumableDigest.Kind(self) != nil && ResumableDigest.isSound }

  /// The names that SFTP's "check-file" and FTP's HASH use for it.
  var sftpName: String? {
    switch self {
    case .md5: "md5"
    case .sha1: "sha1"
    case .sha256: "sha256"
    case .crc32: "crc32"
    case .crc32c: nil
    }
  }
  var ftpName: String? {
    switch self {
    case .md5: "MD5"
    case .sha1: "SHA-1"
    case .sha256: "SHA-256"
    case .crc32: "CRC32"
    case .crc32c: nil
    }
  }
}

/// Several checksums of the same bytes at once.
///
/// It isn't `Sendable`: it stays inside the actor that sends the file.
struct Checksums {
  private var md5: Insecure.MD5?
  private var sha1: Insecure.SHA1?
  private var sha256: SHA256?
  /// MD5, SHA-1 and SHA-256 of a whole file instead, whose state a checkpoint can keep.
  private var resumable: [ResumableDigest] = []
  private var crc32: CRC32?
  private var crc32c: CRC32?
  /// The ones it works out. After an upload was continued, only those that can go on are left.
  private(set) var kinds: Set<Checksum>
  /// How many bytes went into them, counted from the file's first one.
  private(set) var count: Int64 = 0

  init(_ kinds: Set<Checksum>) {
    self.kinds = kinds
    if kinds.contains(.md5) { md5 = Insecure.MD5() }
    if kinds.contains(.sha1) { sha1 = Insecure.SHA1() }
    if kinds.contains(.sha256) { sha256 = SHA256() }
    if kinds.contains(.crc32) { crc32 = CRC32(.ieee) }
    if kinds.contains(.crc32c) { crc32c = CRC32(.castagnoli) }
  }

  /// Of a whole file, which may go on after Swirl was started again, so MD5, SHA-1 and SHA-256 are Swirl's own, whose state a
  /// checkpoint keeps. Goes on where a checkpoint left off, at `offset`. What can't be continued is left out.
  init(_ kinds: Set<Checksum>, continuing state: [String: String]?, at offset: Int64) {
    let own = ResumableDigest.isSound ? kinds.compactMap(ResumableDigest.Kind.init) : []
    self.init(offset > 0 ? [] : kinds.subtracting(own.map(\.checksum)))
    let state = state ?? [:]
    for kind in own {
      if offset <= 0 {
        resumable.append(ResumableDigest(kind))
      } else if let text = state[kind.checksum.rawValue], let value = ResumableDigest(kind, state: text, length: offset) {
        resumable.append(value)
      } else {
        continue
      }
      self.kinds.insert(kind.checksum)
    }
    guard offset > 0 else { return }
    count = offset
    if kinds.contains(.crc32), let text = state[Checksum.crc32.rawValue], let value = CRC32(.ieee, state: text) {
      crc32 = value
      self.kinds.insert(.crc32)
    }
    if kinds.contains(.crc32c), let text = state[Checksum.crc32c.rawValue], let value = CRC32(.castagnoli, state: text) {
      crc32c = value
      self.kinds.insert(.crc32c)
    }
  }

  mutating func update(_ data: Data) {
    guard !data.isEmpty else { return }
    md5?.update(data: data)
    sha1?.update(data: data)
    sha256?.update(data: data)
    for index in resumable.indices { resumable[index].update(data) }
    crc32?.update(data)
    crc32c?.update(data)
    count += Int64(data.count)
  }

  /// The checksums of everything so far.
  func finalize() -> [Checksum: Data] {
    var result: [Checksum: Data] = [:]
    if let md5 { result[.md5] = Data(md5.finalize()) }
    if let sha1 { result[.sha1] = Data(sha1.finalize()) }
    if let sha256 { result[.sha256] = Data(sha256.finalize()) }
    for digest in resumable { result[digest.kind.checksum] = digest.finalize() }
    if let crc32 { result[.crc32] = crc32.bytes }
    if let crc32c { result[.crc32c] = crc32c.bytes }
    return result
  }

  /// What a checkpoint keeps of those that can be continued.
  var state: [String: String] {
    var result: [String: String] = [:]
    for digest in resumable { result[digest.kind.checksum.rawValue] = digest.state }
    if let crc32 { result[Checksum.crc32.rawValue] = crc32.state }
    if let crc32c { result[Checksum.crc32c.rawValue] = crc32c.state }
    return result
  }

  /// The checksums of one piece of data.
  static func of(_ data: Data, _ kinds: Set<Checksum>) -> [Checksum: Data] {
    var sums = Checksums(kinds)
    sums.update(data)
    return sums.finalize()
  }
}

/// CRC-32 in its reflected form: the usual one of zlib and FTP's XCRC, or Castagnoli's, which Google Cloud Storage states.
struct CRC32: Sendable, Equatable {
  enum Kind: Sendable { case ieee, castagnoli }

  private let kind: Kind
  private var register: UInt32 = 0xFFFF_FFFF

  init(_ kind: Kind) { self.kind = kind }

  /// From what `state` gave.
  init?(_ kind: Kind, state: String) {
    guard state.count == 8, let register = UInt32(state, radix: 16) else { return nil }
    self.kind = kind
    self.register = register
  }

  var state: String { String(format: "%08x", register) }
  var value: UInt32 { ~register }
  /// The value as services send it, the most significant byte first.
  var bytes: Data { withUnsafeBytes(of: value.bigEndian) { Data($0) } }

  mutating func update(_ data: Data) {
    let table = kind == .ieee ? Self.ieee : Self.castagnoli
    var crc = register
    data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
      table.withUnsafeBufferPointer { table in
        for byte in bytes { crc = table[Int((crc ^ UInt32(byte)) & 0xFF)] ^ (crc >> 8) }
      }
    }
    register = crc
  }

  private static let ieee = table(0xEDB8_8320)
  private static let castagnoli = table(0x82F6_3B78)

  private static func table(_ polynomial: UInt32) -> [UInt32] {
    (0..<256).map { index in
      var value = UInt32(index)
      for _ in 0..<8 { value = value & 1 == 1 ? (value >> 1) ^ polynomial : value >> 1 }
      return value
    }
  }
}

extension Data {
  /// Lowercase hexadecimal, as most services write checksums in text.
  var hexString: String { map { String(format: "%02x", $0) }.joined() }

  /// From hexadecimal in either case. Nil for anything else.
  init?(hexString text: some StringProtocol) {
    let digits = Array(text.utf8)
    guard digits.count.isMultiple(of: 2) else { return nil }
    var bytes = [UInt8]()
    bytes.reserveCapacity(digits.count / 2)
    func value(_ digit: UInt8) -> UInt8? {
      switch digit {
      case 0x30...0x39: digit - 0x30
      case 0x41...0x46: digit - 0x41 + 10
      case 0x61...0x66: digit - 0x61 + 10
      default: nil
      }
    }
    var index = 0
    while index < digits.count {
      guard let high = value(digits[index]), let low = value(digits[index + 1]) else { return nil }
      bytes.append(high << 4 | low)
      index += 2
    }
    self.init(bytes)
  }
}
