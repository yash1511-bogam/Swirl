import Foundation

/// rclone's crypt format, written after its documentation: what the keys are made of, how names are encrypted, and how a
/// file is laid out at the service.
///
/// A file starts with a header of "RCLONE\0\0" and a random 24-byte nonce. Then come chunks of 64 KiB, each sealed by
/// itself with NaCl's secretbox under the nonce plus the chunk's number, so a chunk can be read without the ones before it,
/// and chunks can't be moved, left out in the middle or changed. Only the last chunk is shorter. An empty file is only its
/// header. Names are encrypted one folder at a time with EME over AES-256, so the same name always becomes the same text.
struct CryptCipher: Sendable {
  static let magic: [UInt8] = Array("RCLONE".utf8) + [0, 0]
  static let nonceSize = SecretBox.nonceSize
  static let headerSize = 8 + nonceSize
  static let chunkData = 64 << 10
  static let chunkSize = chunkData + SecretBox.overhead
  /// rclone's salt for when there's no second password.
  static let defaultSalt: [UInt8] = [0xA8, 0x0D, 0xF4, 0x3A, 0x8F, 0xBD, 0x03, 0x08, 0xA7, 0xCA, 0xB8, 0x3E, 0x58, 0x1F, 0x86, 0xB1]
  /// What rclone adds to files whose names aren't encrypted.
  static let suffix = ".bin"
  /// The data key, the name key and the name tweak, in that order.
  static let keyLength = 32 + 32 + 16

  let dataKey: SalsaKey
  private let nameKey: [UInt8]
  private let tweak: [UInt8]
  private let aes: AESBlocks
  let names: CloudEncryption.Names
  let encryptsFolderNames: Bool
  let encoding: CloudEncryption.Encoding

  /// - Parameter keys: `keyLength` bytes, from `keys(password:salt:)`.
  init(keys: [UInt8], names: CloudEncryption.Names, encryptsFolderNames: Bool, encoding: CloudEncryption.Encoding) {
    precondition(keys.count == Self.keyLength, "rclone's crypt has 80 bytes of keys")
    dataKey = SalsaKey(keys[0..<32])
    nameKey = Array(keys[32..<64])
    tweak = Array(keys[64..<80])
    aes = AESBlocks(key: nameKey)
    self.names = names
    self.encryptsFolderNames = encryptsFolderNames
    self.encoding = encoding
  }

  /// The keys, with scrypt as rclone makes them: N = 16384, r = 8, p = 1. The second password is the salt, if there is one.
  /// It takes a moment and 16 MiB, so it's never done on the main thread. An empty password gives keys of zeros, as in
  /// rclone's own tests; Swirl doesn't let anyone choose one.
  static func keys(password: String, salt: String) throws -> [UInt8] {
    guard !password.isEmpty else { return [UInt8](repeating: 0, count: keyLength) }
    let salt = salt.isEmpty ? defaultSalt : Array(salt.utf8)
    return try Scrypt.derive(password: Array(password.utf8), salt: salt, cost: 16384, blockSize: 8, parallelism: 1, length: keyLength)
  }

  // MARK: Paths

  /// Where a file or folder is at the service, below the folder for encrypted files. Each part is encrypted by itself, as rclone's
  /// `EncryptFileName` and `EncryptDirName` do: folders on the way aren't encrypted if folder names aren't, and only the
  /// last part's version suffix stays readable.
  func encryptedPath(_ path: String, isFolder: Bool) throws -> String {
    let parts = path.split(separator: "/").map(String.init)
    guard !parts.isEmpty else { return "" }
    if names == .off { return isFolder ? path : path + Self.suffix }
    var result = [String]()
    for (index, part) in parts.enumerated() {
      let isLast = index == parts.count - 1
      let isFolderName = !isLast || isFolder
      if isFolderName && !encryptsFolderNames { result.append(part) } else { result.append(try encryptPart(part, isLast: isLast)) }
    }
    return result.joined(separator: "/")
  }

  /// The name of one file or folder at the service, for an item in a folder whose place there is known.
  func encryptedName(_ name: String, isFolder: Bool) throws -> String {
    switch names {
    case .off: return isFolder ? name : name + Self.suffix
    case .standard, .obfuscate:
      if isFolder && !encryptsFolderNames { return name }
      return try encryptPart(name, isLast: true)
    }
  }

  /// The name that was encrypted, or nil if it isn't one of these: another password, other settings, or not encrypted at all.
  func decryptedName(_ name: String, isFolder: Bool) -> String? {
    let plain: String?
    switch names {
    case .off:
      if isFolder {
        plain = name
      } else {
        // Only files that end in the suffix, and that are more than it.
        guard name.hasSuffix(Self.suffix), name.utf8.count > Self.suffix.utf8.count else { return nil }
        let rest = String(name.dropLast(Self.suffix.count))
        if Self.hasVersion(rest), let split = Self.splitVersion(rest), split.name.isEmpty { return nil }
        plain = rest
      }
    case .standard, .obfuscate:
      plain = isFolder && !encryptsFolderNames ? name : decryptPart(name)
    }
    guard let plain, CloudPath.isValidName(plain) else { return nil }
    return plain
  }

  /// What a path at the service was, as rclone's `DecryptFileName` and `DecryptDirName` read it: folders on the way have no
  /// version suffix of their own. Nil if any part of it doesn't decrypt.
  func decryptedPath(_ path: String, isFolder: Bool) -> String? {
    let parts = path.split(separator: "/").map(String.init)
    guard !parts.isEmpty else { return nil }
    var result = [String]()
    for (index, part) in parts.enumerated() {
      let isLast = index == parts.count - 1
      let plain: String?
      if isLast {
        plain = decryptedName(part, isFolder: isFolder)
      } else if names == .off || !encryptsFolderNames {
        plain = part
      } else {
        plain = decryptSegment(part)
      }
      guard let plain, CloudPath.isValidName(plain) else { return nil }
      result.append(plain)
    }
    return result.joined(separator: "/")
  }

  /// One part of a path. The last one's version suffix, which some services add to old versions of a file, stays as it is.
  private func encryptPart(_ part: String, isLast: Bool) throws -> String {
    if isLast, Self.hasVersion(part), let split = Self.splitVersion(part) {
      let encrypted = try encryptSegment(split.name)
      return Self.addVersion(split.version, to: encrypted)
    }
    return try encryptSegment(part)
  }

  private func decryptPart(_ part: String) -> String? {
    if Self.hasVersion(part), let split = Self.splitVersion(part) {
      return decryptSegment(split.name).map { Self.addVersion(split.version, to: $0) }
    }
    return decryptSegment(part)
  }

  private func encryptSegment(_ plain: String) throws -> String {
    guard !plain.isEmpty else { return "" }
    switch names {
    case .standard:
      let encrypted = try EME.encrypt(PKCS7.pad(Array(plain.utf8)), tweak: tweak, with: aes)
      return encoding == .base32 ? NameEncoding.base32(encrypted) : NameEncoding.base64(encrypted)
    case .obfuscate: return obfuscate(plain)
    case .off: return plain
    }
  }

  private func decryptSegment(_ text: String) -> String? {
    guard !text.isEmpty else { return "" }
    switch names {
    case .standard:
      // Checked before decoding, because a service's names can be of any length: EME takes 2 KiB at most.
      guard text.utf8.count <= 2 * 16 * EME.mostBlocks,
        let raw = encoding == .base32 ? NameEncoding.fromBase32(text) : NameEncoding.fromBase64(text), !raw.isEmpty,
        raw.count.isMultiple(of: 16), raw.count <= 16 * EME.mostBlocks,
        let padded = try? EME.decrypt(raw, tweak: tweak, with: aes), let plain = PKCS7.unpad(padded)
      else { return nil }
      return String(validating: plain, as: UTF8.self)
    case .obfuscate: return deobfuscate(text)
    case .off: return text
    }
  }

  // MARK: Obfuscation

  /// rclone's rotation: the sum of the name's characters says how far, and is written in front of it; the name key adds to
  /// that. Digits stay digits, ASCII letters letters, Latin-1 Latin-1, and others stay in their block of 256. "!" quotes.
  private func obfuscate(_ plain: String) -> String {
    let start = plain.unicodeScalars.reduce(0) { $0 + Int($1.value) } % 256
    var result = String.UnicodeScalarView()
    result.append(contentsOf: "\(start).".unicodeScalars)
    let distance = start + keySum
    for scalar in plain.unicodeScalars {
      let value = Int(scalar.value)
      switch value {
      case 0x21:
        result.append(contentsOf: "!!".unicodeScalars)
      case 0x30...0x39:
        result.append(Self.scalar(0x30 + (value - 0x30 + distance % 9 + 1) % 10))
      case 0x41...0x5A, 0x61...0x7A:
        var place = value - 0x41
        if place >= 26 { place -= 6 }
        place = (place + distance % 25 + 1) % 52
        if place >= 26 { place += 6 }
        result.append(Self.scalar(0x41 + place))
      case 0xA0...0xFF:
        result.append(Self.scalar(0xA0 + (value - 0xA0 + distance % 95 + 1) % 96))
      case 0x100...:
        let base = value - value % 256
        if let moved = Unicode.Scalar(UInt32(base + (value - base + distance % 127 + 1) % 256)) {
          result.append(moved)
        } else {
          // It would land among the surrogates, which aren't characters, so it stays, quoted.
          result.append("!")
          result.append(scalar)
        }
      default:
        result.append(scalar)
      }
    }
    return String(result)
  }

  private func deobfuscate(_ text: String) -> String? {
    let scalars = text.unicodeScalars
    guard let dot = scalars.firstIndex(of: ".") else { return nil }
    let number = String(String.UnicodeScalarView(scalars[..<dot]))
    let rest = scalars[scalars.index(after: dot)...]
    // Names that weren't valid UTF-8 were only quoted. Swift's strings always are, but rclone may have made such names.
    if number == "!" { return String(String.UnicodeScalarView(rest)) }
    guard (1...3).contains(number.utf8.count), number.utf8.allSatisfy({ (0x30...0x39).contains($0) }), let start = Int(number), start < 256 else {
      return nil
    }
    let distance = start + keySum
    var result = String.UnicodeScalarView()
    var isQuoted = false
    for scalar in rest {
      let value = Int(scalar.value)
      if isQuoted {
        result.append(scalar)
        isQuoted = false
        continue
      }
      switch value {
      case 0x21:
        isQuoted = true
      case 0x30...0x39:
        var digit = value - 0x30 - (distance % 9 + 1)
        if digit < 0 { digit += 10 }
        result.append(Self.scalar(0x30 + digit))
      case 0x41...0x5A, 0x61...0x7A:
        var place = value - 0x41
        if place >= 26 { place -= 6 }
        place -= distance % 25 + 1
        if place < 0 { place += 52 }
        if place >= 26 { place += 6 }
        result.append(Self.scalar(0x41 + place))
      case 0xA0...0xFF:
        var offset = value - 0xA0 - (distance % 95 + 1)
        if offset < 0 { offset += 96 }
        result.append(Self.scalar(0xA0 + offset))
      case 0x100...:
        let base = value - value % 256
        var offset = value - base - (distance % 127 + 1)
        if offset < 0 { offset += 256 }
        guard let moved = Unicode.Scalar(UInt32(base + offset)) else { return nil }
        result.append(moved)
      default:
        result.append(scalar)
      }
    }
    // A quote at the end quotes nothing, which rclone never writes.
    guard !isQuoted else { return nil }
    return String(result)
  }

  private var keySum: Int { nameKey.reduce(0) { $0 + Int($1) } }

  /// Only ever called with values in the ranges above, which are all characters.
  private static func scalar(_ value: Int) -> Unicode.Scalar { Unicode.Scalar(UInt32(value)) ?? "?" }

  // MARK: Version suffixes

  /// "-v2006-01-02-150405-000", which rclone keeps outside of what's encrypted, as its `lib/version` finds it.
  private static let versionLength = 23

  /// Whether the name has the shape of a version suffix anywhere, which is what rclone looks for first.
  static func hasVersion(_ name: String) -> Bool {
    let bytes = Array(name.utf8)
    guard bytes.count >= versionLength else { return false }
    return (0...(bytes.count - versionLength)).contains { isVersionShape(bytes[$0..<$0 + versionLength]) }
  }

  /// The name without the suffix that ends its base (before the extension), and the suffix, if it's a real date and time.
  static func splitVersion(_ name: String) -> (name: String, version: String)? {
    let (base, ext) = splitExtension(name)
    let bytes = Array(base.utf8)
    guard bytes.count >= versionLength else { return nil }
    let version = bytes[(bytes.count - versionLength)...]
    guard isVersionShape(version) else { return nil }
    func number(_ range: Range<Int>) -> Int { range.reduce(0) { $0 * 10 + Int(version[version.startIndex + $1] - 0x30) } }
    let year = number(2..<6), month = number(7..<9), day = number(10..<12)
    let hour = number(13..<15), minute = number(15..<17), second = number(17..<19)
    guard (1...12).contains(month), day >= 1, day <= daysIn(month, of: year), hour < 24, minute < 60, second < 60 else { return nil }
    return (String(decoding: bytes[..<(bytes.count - versionLength)], as: UTF8.self) + ext, String(decoding: version, as: UTF8.self))
  }

  static func addVersion(_ version: String, to name: String) -> String {
    let (base, ext) = splitExtension(name)
    return base + version + ext
  }

  /// "-v" and digits, with dashes where the date and time have them.
  private static func isVersionShape(_ bytes: ArraySlice<UInt8>) -> Bool {
    guard bytes.count == versionLength else { return false }
    for (offset, byte) in bytes.enumerated() {
      switch offset {
      case 0, 6, 9, 12, 19: if byte != 0x2D { return false }
      case 1: if byte != 0x76 { return false }
      default: if !(0x30...0x39).contains(byte) { return false }
      }
    }
    return true
  }

  private static func daysIn(_ month: Int, of year: Int) -> Int {
    switch month {
    case 2: (year % 4 == 0 && year % 100 != 0) || year % 400 == 0 ? 29 : 28
    case 4, 6, 9, 11: 30
    default: 31
    }
  }

  /// The name before and from its last dot. A name that only has a dot at its start is all base, as rclone splits it.
  static func splitExtension(_ name: String) -> (base: String, ext: String) {
    guard let dot = name.utf8.lastIndex(of: 0x2E) else { return (name, "") }
    let base = String(decoding: name.utf8[..<dot], as: UTF8.self), ext = String(decoding: name.utf8[dot...], as: UTF8.self)
    return base.isEmpty ? (ext, "") : (base, ext)
  }

  // MARK: Contents

  /// How large a file of this size is at the service.
  static func encryptedSize(_ size: Int64) -> Int64 {
    let chunks = size / Int64(chunkData), rest = size % Int64(chunkData)
    // A size can be a stranger's, such as a web server's, so one whose encrypted size is no number gets the largest.
    let (body, isTooLarge) = chunks.multipliedReportingOverflow(by: Int64(chunkSize))
    let (total, isBeyond) = body.addingReportingOverflow(Int64(headerSize) + (rest > 0 ? Int64(SecretBox.overhead) + rest : 0))
    return isTooLarge || isBeyond ? .max : total
  }

  /// How large the file was, for one of this size at the service. Nil for sizes no encrypted file can have.
  static func decryptedSize(_ size: Int64) -> Int64? {
    // Checked before it's subtracted from: a service's size can be any number, Int64.min too.
    guard size >= Int64(headerSize) else { return nil }
    let body = size - Int64(headerSize)
    let chunks = body / Int64(chunkSize), rest = body % Int64(chunkSize)
    // A chunk has at least one byte after its tag.
    guard rest == 0 || rest > Int64(SecretBox.overhead) else { return nil }
    return chunks * Int64(chunkData) + (rest > 0 ? rest - Int64(SecretBox.overhead) : 0)
  }

  /// Where a chunk starts at the service.
  static func chunkOffset(_ chunk: Int64) -> Int64 { Int64(headerSize) + chunk * Int64(chunkSize) }

  static func header(nonce: [UInt8]) -> Data { Data(magic + nonce) }

  /// The nonce of a header, if it's one.
  static func nonce(fromHeader header: Data) -> [UInt8]? {
    guard header.count >= headerSize, Array(header.prefix(8)) == magic else { return nil }
    return Array(header.dropFirst(8).prefix(nonceSize))
  }

  /// The nonce plus a chunk's number, as one little-endian number of 192 bits.
  static func nonce(_ nonce: [UInt8], plus chunk: UInt64) -> [UInt8] {
    var result = nonce
    var carry = chunk
    var index = 0
    while carry != 0, index < result.count {
      let sum = UInt64(result[index]) + (carry & 0xFF)
      result[index] = UInt8(truncatingIfNeeded: sum)
      carry = (carry >> 8) + (sum >> 8)
      index += 1
    }
    return result
  }

  /// Seals one chunk of at most 64 KiB, appending it to `output`.
  func seal(_ chunk: UnsafeRawBufferPointer, number: UInt64, nonce: [UInt8], into output: inout Data) {
    SecretBox.seal(chunk, nonce: Self.nonce(nonce, plus: number), key: dataKey, into: &output)
  }

  /// Opens one sealed chunk, appending what it holds to `output`. False if it isn't the one that was sealed there.
  func open(_ chunk: UnsafeRawBufferPointer, number: UInt64, nonce: [UInt8], into output: inout Data) -> Bool {
    guard chunk.count > SecretBox.overhead, chunk.count <= Self.chunkSize else { return false }
    return SecretBox.open(chunk, nonce: Self.nonce(nonce, plus: number), key: dataKey, into: &output)
  }

  /// A whole file, encrypted with this nonce, for tests and small files.
  func encrypt(_ plain: Data, nonce: [UInt8]) -> Data {
    var output = Self.header(nonce: nonce)
    plain.withUnsafeBytes { bytes in
      var offset = 0, number: UInt64 = 0
      while offset < bytes.count {
        let end = min(offset + Self.chunkData, bytes.count)
        seal(UnsafeRawBufferPointer(rebasing: bytes[offset..<end]), number: number, nonce: nonce, into: &output)
        offset = end
        number += 1
      }
    }
    return output
  }

  /// A whole file, decrypted. Nil if anything in it isn't what was encrypted.
  func decrypt(_ file: Data) -> Data? {
    guard let nonce = Self.nonce(fromHeader: file), Self.decryptedSize(Int64(file.count)) != nil else { return nil }
    var output = Data()
    let isWhole = file.withUnsafeBytes { bytes in
      var offset = Self.headerSize, number: UInt64 = 0
      while offset < bytes.count {
        let end = min(offset + Self.chunkSize, bytes.count)
        guard open(UnsafeRawBufferPointer(rebasing: bytes[offset..<end]), number: number, nonce: nonce, into: &output) else { return false }
        offset = end
        number += 1
      }
      return true
    }
    return isWhole ? output : nil
  }
}

/// The two ways rclone writes encrypted names: base32hex in small letters without padding, or URL-safe base64 without padding.
enum NameEncoding {
  private static let base32Digits = Array("0123456789abcdefghijklmnopqrstuv".utf8)
  private static let base64Digits = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_".utf8)

  static func base32(_ bytes: [UInt8]) -> String { encode(bytes, bits: 5, digits: base32Digits) }
  static func base64(_ bytes: [UInt8]) -> String { encode(bytes, bits: 6, digits: base64Digits) }

  /// Either case, as rclone reads it. Nil for anything else, also padding.
  static func fromBase32(_ text: String) -> [UInt8]? {
    guard ![1, 3, 6].contains(text.utf8.count % 8) else { return nil }
    return decode(text, bits: 5) { byte in
      switch byte {
      case 0x30...0x39: byte - 0x30
      case 0x61...0x76: byte - 0x61 + 10
      case 0x41...0x56: byte - 0x41 + 10
      default: nil
      }
    }
  }

  static func fromBase64(_ text: String) -> [UInt8]? {
    guard text.utf8.count % 4 != 1 else { return nil }
    return decode(text, bits: 6) { byte in
      switch byte {
      case 0x41...0x5A: byte - 0x41
      case 0x61...0x7A: byte - 0x61 + 26
      case 0x30...0x39: byte - 0x30 + 52
      case 0x2D: 62
      case 0x5F: 63
      default: nil
      }
    }
  }

  private static func encode(_ bytes: [UInt8], bits: Int, digits: [UInt8]) -> String {
    var output = [UInt8]()
    output.reserveCapacity((bytes.count * 8 + bits - 1) / bits)
    var buffer: UInt32 = 0, count = 0
    let mask = UInt32(1 << bits - 1)
    for byte in bytes {
      buffer = buffer << 8 | UInt32(byte)
      count += 8
      while count >= bits {
        count -= bits
        output.append(digits[Int((buffer >> UInt32(count)) & mask)])
      }
    }
    if count > 0 { output.append(digits[Int((buffer << UInt32(bits - count)) & mask)]) }
    return String(decoding: output, as: UTF8.self)
  }

  private static func decode(_ text: String, bits: Int, value: (UInt8) -> UInt8?) -> [UInt8]? {
    var output = [UInt8]()
    output.reserveCapacity(text.utf8.count * bits / 8)
    var buffer: UInt32 = 0, count = 0
    for byte in text.utf8 {
      guard let digit = value(byte) else { return nil }
      buffer = (buffer << UInt32(bits) | UInt32(digit)) & 0xFFFF
      count += bits
      if count >= 8 {
        count -= 8
        output.append(UInt8(truncatingIfNeeded: buffer >> UInt32(count)))
      }
    }
    return output
  }
}
