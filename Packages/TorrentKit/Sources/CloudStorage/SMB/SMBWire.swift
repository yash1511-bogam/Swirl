import Foundation

// SMB 2 and 3 as MS-SMB2 describes them, with NTLM (MS-NLMP) to sign in. Everything is little-endian. Whatever a server
// says about lengths and offsets is checked before it's used, and nothing it sends can make Swirl keep more than a few
// megabytes.

/// What can go wrong in SMB itself, before it's told in the cloud's words.
enum SMBError: Error, Equatable {
  /// An answer that doesn't follow the protocol, or is larger than it may be.
  case malformed
  /// The server said no, with this NTSTATUS.
  case status(UInt32)
}

/// Writes the fields of a message.
struct SMBFields {
  private(set) var data = Data()

  init(capacity: Int = 64) { data.reserveCapacity(capacity) }

  var count: Int { data.count }

  mutating func byte(_ value: UInt8) { data.append(value) }
  mutating func u16(_ value: UInt16) { Swift.withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
  mutating func u32(_ value: UInt32) { Swift.withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
  mutating func u64(_ value: UInt64) { Swift.withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
  mutating func bytes(_ value: some Sequence<UInt8>) { data.append(contentsOf: value) }
  mutating func zeros(_ count: Int) { if count > 0 { data.append(Data(count: count)) } }
  /// Zeros up to the next multiple of `boundary`.
  mutating func align(_ boundary: Int) { zeros((boundary - data.count % boundary) % boundary) }

  /// For fields whose value is only known once what follows them is written.
  mutating func set(_ value: UInt16, at offset: Int) {
    data.replaceSubrange(offset..<offset + 2, with: Swift.withUnsafeBytes(of: value.littleEndian) { Data($0) })
  }
  mutating func set(_ value: UInt32, at offset: Int) {
    data.replaceSubrange(offset..<offset + 4, with: Swift.withUnsafeBytes(of: value.littleEndian) { Data($0) })
  }
}

/// Reads them, never past the end.
struct SMBReader {
  private let bytes: Data
  private(set) var position: Int

  init(_ data: Data, at position: Int = 0) {
    bytes = data.startIndex == 0 ? data : Data(data)
    self.position = position
  }

  var count: Int { bytes.count }
  var isAtEnd: Bool { position >= bytes.count }

  private func check(_ start: Int, _ length: Int) throws {
    guard start >= 0, length >= 0, start <= bytes.count, length <= bytes.count - start else { throw SMBError.malformed }
  }

  func u8(at offset: Int) throws -> UInt8 {
    try check(offset, 1)
    return bytes[offset]
  }
  func u16(at offset: Int) throws -> UInt16 {
    try check(offset, 2)
    return UInt16(bytes[offset]) | UInt16(bytes[offset + 1]) << 8
  }
  func u32(at offset: Int) throws -> UInt32 {
    try check(offset, 4)
    return (0..<4).reduce(UInt32(0)) { $0 | UInt32(bytes[offset + $1]) << (8 * UInt32($1)) }
  }
  func u64(at offset: Int) throws -> UInt64 {
    try check(offset, 8)
    return (0..<8).reduce(UInt64(0)) { $0 | UInt64(bytes[offset + $1]) << (8 * UInt64($1)) }
  }
  func data(at offset: Int, count: Int) throws -> Data {
    try check(offset, count)
    return bytes.subdata(in: offset..<offset + count)
  }

  mutating func u8() throws -> UInt8 {
    let value = try u8(at: position)
    position += 1
    return value
  }
  mutating func u16() throws -> UInt16 {
    let value = try u16(at: position)
    position += 2
    return value
  }
  mutating func u32() throws -> UInt32 {
    let value = try u32(at: position)
    position += 4
    return value
  }
  mutating func u64() throws -> UInt64 {
    let value = try u64(at: position)
    position += 8
    return value
  }
  mutating func data(_ count: Int) throws -> Data {
    let value = try data(at: position, count: count)
    position += count
    return value
  }
}

enum SMBText {
  static func utf16(_ text: String) -> Data {
    var data = Data(capacity: text.utf16.count * 2)
    for unit in text.utf16 { Swift.withUnsafeBytes(of: unit.littleEndian) { data.append(contentsOf: $0) } }
    return data
  }

  /// Nil for anything that isn't whole UTF-16, such as a name cut in half.
  static func string(_ data: Data) -> String? {
    guard data.count.isMultiple(of: 2) else { return nil }
    let bytes = [UInt8](data)
    let units = stride(from: 0, to: bytes.count, by: 2).map { UInt16(bytes[$0]) | UInt16(bytes[$0 + 1]) << 8 }
    return String(validating: units, as: UTF16.self)
  }

  /// Windows counts time in tenths of microseconds since 1601.
  static func date(_ time: UInt64) -> Date? {
    guard time > 0, time < 0x7FFF_FFFF_FFFF_FFFF else { return nil }
    return Date(timeIntervalSince1970: Double(time) / 10_000_000 - 11_644_473_600)
  }
  static func time(_ date: Date) -> UInt64 { UInt64(max((date.timeIntervalSince1970 + 11_644_473_600) * 10_000_000, 0)) }

  static func random(_ count: Int) -> Data { Data((0..<count).map { _ in UInt8.random(in: .min ... .max) }) }
}

/// Names as the server keeps them. Characters that Windows can't have in a name become the full-width ones that look the
/// same, as rclone and others do, and back again when a folder is listed. Dots and spaces at the end, which Windows would
/// drop, are kept the same way.
enum SMBName {
  private static let mapped: Set<UInt32> = [0x22, 0x2A, 0x3A, 0x3C, 0x3E, 0x3F, 0x5C, 0x7C]

  static func encode(_ name: String) -> String {
    var scalars = String.UnicodeScalarView()
    for scalar in name.unicodeScalars {
      switch scalar.value {
      case 0x01...0x1F: scalars.append(Unicode.Scalar(0x2400 + scalar.value) ?? scalar)
      case let value where mapped.contains(value): scalars.append(Unicode.Scalar(value + 0xFEE0) ?? scalar)
      default: scalars.append(scalar)
      }
    }
    if let last = scalars.last, last == "." || last == " " {
      scalars.removeLast()
      scalars.append(last == "." ? "\u{FF0E}" : "\u{2420}")
    }
    return String(scalars)
  }

  static func decode(_ name: String) -> String {
    var scalars = String.UnicodeScalarView()
    for scalar in name.unicodeScalars {
      let value = scalar.value
      scalars.append(value > 0xFEE0 && mapped.contains(value - 0xFEE0) ? Unicode.Scalar(value - 0xFEE0) ?? scalar : scalar)
    }
    if let last = scalars.last, last == "\u{FF0E}" || last == "\u{2420}" {
      scalars.removeLast()
      scalars.append(last == "\u{FF0E}" ? "." : " ")
    }
    return String(scalars)
  }

  /// A name of the app's, as it goes to the server. Nothing in it can reach outside the folder it's meant for.
  static func checked(_ name: String) throws -> String {
    guard CloudPath.isValidName(name) else { throw CloudError.invalidName }
    return encode(name)
  }
}

/// The NTSTATUS values that SMB answers with, and what they mean for people.
enum SMBStatus {
  static let success: UInt32 = 0
  static let pending: UInt32 = 0x0000_0103
  static let bufferOverflow: UInt32 = 0x8000_0005
  static let noMoreFiles: UInt32 = 0x8000_0006
  static let moreProcessing: UInt32 = 0xC000_0016
  static let invalidParameter: UInt32 = 0xC000_000D
  static let invalidHandle: UInt32 = 0xC000_0008
  static let invalidDeviceRequest: UInt32 = 0xC000_0010
  static let endOfFile: UInt32 = 0xC000_0011
  static let noSuchFile: UInt32 = 0xC000_000F
  static let accessDenied: UInt32 = 0xC000_0022
  static let objectNameInvalid: UInt32 = 0xC000_0033
  static let objectNameNotFound: UInt32 = 0xC000_0034
  static let objectNameCollision: UInt32 = 0xC000_0035
  static let objectPathInvalid: UInt32 = 0xC000_0039
  static let objectPathNotFound: UInt32 = 0xC000_003A
  static let objectPathSyntaxBad: UInt32 = 0xC000_003B
  static let sharingViolation: UInt32 = 0xC000_0043
  static let quotaExceeded: UInt32 = 0xC000_0044
  static let deletePending: UInt32 = 0xC000_0056
  static let noSuchUser: UInt32 = 0xC000_0064
  static let wrongPassword: UInt32 = 0xC000_006A
  static let logonFailure: UInt32 = 0xC000_006D
  static let accountRestriction: UInt32 = 0xC000_006E
  static let invalidLogonHours: UInt32 = 0xC000_006F
  static let invalidWorkstation: UInt32 = 0xC000_0070
  static let passwordExpired: UInt32 = 0xC000_0071
  static let accountDisabled: UInt32 = 0xC000_0072
  static let diskFull: UInt32 = 0xC000_007F
  static let insufficientResources: UInt32 = 0xC000_009A
  static let ioTimeout: UInt32 = 0xC000_00B5
  static let fileIsADirectory: UInt32 = 0xC000_00BA
  static let notSupported: UInt32 = 0xC000_00BB
  static let badNetworkPath: UInt32 = 0xC000_00BE
  static let networkNameDeleted: UInt32 = 0xC000_00C9
  static let networkAccessDenied: UInt32 = 0xC000_00CA
  static let badNetworkName: UInt32 = 0xC000_00CC
  static let requestNotAccepted: UInt32 = 0xC000_00D0
  static let notSameDevice: UInt32 = 0xC000_00D4
  static let directoryNotEmpty: UInt32 = 0xC000_0101
  static let notADirectory: UInt32 = 0xC000_0103
  static let cancelled: UInt32 = 0xC000_0120
  static let cannotDelete: UInt32 = 0xC000_0121
  static let fileClosed: UInt32 = 0xC000_0128
  static let logonTypeNotGranted: UInt32 = 0xC000_015B
  static let accountExpired: UInt32 = 0xC000_0193
  static let fsDriverRequired: UInt32 = 0xC000_019C
  static let userSessionDeleted: UInt32 = 0xC000_0203
  static let passwordMustChange: UInt32 = 0xC000_0224
  static let notFound: UInt32 = 0xC000_0225
  static let accountLockedOut: UInt32 = 0xC000_0234
  static let pathNotCovered: UInt32 = 0xC000_0257
  static let networkSessionExpired: UInt32 = 0xC000_035C

  /// In the cloud's words, for something called `name`.
  static func error(_ code: UInt32, _ name: String) -> CloudError {
    switch code {
    case noSuchFile, objectNameNotFound, objectPathNotFound, notFound: .notFound(name)
    case objectNameCollision, fileIsADirectory: .alreadyExists(name)
    case objectNameInvalid, objectPathInvalid, objectPathSyntaxBad: .invalidName
    case accessDenied, networkAccessDenied, cannotDelete, logonTypeNotGranted: .accessDenied
    case logonFailure, noSuchUser, wrongPassword: .invalidCredentials
    case passwordExpired, passwordMustChange: CloudError.passwordExpired
    case accountRestriction, invalidLogonHours, invalidWorkstation, accountDisabled, accountExpired, accountLockedOut: .server(SMBWords.accountBlocked)
    case diskFull, quotaExceeded: .storageFull
    case sharingViolation, deletePending, insufficientResources, requestNotAccepted: .busy
    case ioTimeout: .timedOut
    case networkNameDeleted, userSessionDeleted, networkSessionExpired, fileClosed, invalidHandle, cancelled: .offline
    case badNetworkName: .server(SMBWords.noShare(name))
    case badNetworkPath: .hostNotFound(name)
    case directoryNotEmpty: .server(SMBWords.notEmpty(name))
    case pathNotCovered: .server(SMBWords.dfs)
    default: .server(SMBWords.failed(String(format: "0x%08X", code)))
    }
  }
}
