#if os(Android)
import Android
#elseif os(Linux)
import Glibc
#else
import Darwin
#endif
import Foundation

/// Why an archive wasn't unpacked, or not all of it, in words for people.
public enum UnpackError: Error, LocalizedError, Sendable, Hashable {
  /// It's damaged, or not what its name says.
  case damaged(String)
  /// A kind of archive, or a way of packing, that Swirl can't read, such as RAR, 7z or a password.
  case unsupported(String, kind: String)
  /// It would take more room than there is, or than is allowed.
  case tooLarge(String)
  case tooManyFiles(String)
  /// It unpacks to far more than it holds, as archives that are made to fill a disk do.
  case suspicious(String)
  case tooSlow(String)
  /// Something on this device went wrong.
  case cantWrite(String, reason: String)

  public var errorDescription: String? {
    switch self {
    case .damaged(let name): String(localized: "“\(name)” is damaged, or isn’t an archive.")
    case .unsupported(let name, let kind): String(localized: "Swirl can’t unpack “\(name)”: \(kind)")
    case .tooLarge(let name): String(localized: "“\(name)” would take more room than there is to unpack it.")
    case .tooManyFiles(let name): String(localized: "“\(name)” has too many files to unpack.")
    case .suspicious(let name): String(localized: "“\(name)” unpacks to far more than it holds, like an archive made to fill the disk. It wasn’t unpacked.")
    case .tooSlow(let name): String(localized: "Unpacking “\(name)” took too long, so it was stopped.")
    case .cantWrite(let name, let reason): String(localized: "Couldn’t unpack “\(name)”: \(reason)")
    }
  }

  /// Names for kinds Swirl doesn't read, said in the messages above.
  static var rar: String { String(localized: "it’s a RAR archive, which Swirl doesn’t read.") }
  static var sevenZip: String { String(localized: "it’s a 7z archive, which Swirl doesn’t read.") }
  static var otherKind: String { String(localized: "it’s packed in a way Swirl doesn’t read, such as bzip2 or Zstandard.") }
  static var split: String { String(localized: "it’s split into several files.") }
  static var password: String { String(localized: "it’s protected with a password.") }
}

/// A problem inside a decoder, which the unpacker turns into an `UnpackError` with the archive's name.
enum ArchiveProblem: Error {
  case damaged
  /// What it is, in the words that follow "Swirl can't unpack …".
  case unsupported(String)
  /// Entries that share their data, as archives made to fill a disk have.
  case suspicious
  case tooManyFiles
  /// The limits of `UnpackLimits` were reached, or the disk couldn't take it.
  case limit(UnpackError)
}

/// Reads part of a file, a buffer at a time, and counts what it handed out. Decoders read from it in one task.
final class ByteReader {
  private let fd: Int32
  private let data: Data?
  private var position: Int64
  private var left: Int64
  private let buffer: UnsafeMutableRawBufferPointer
  private var start = 0
  private var end = 0
  /// Bytes that were given back, the next one last.
  private var returned: [UInt8] = []
  /// What was handed out so far.
  private(set) var consumed: Int64 = 0

  static let bufferSize = 256 * 1024

  /// - Parameters:
  ///   - offset: Where to start in the file.
  ///   - length: How much may be read, at most.
  init(fd: Int32, offset: Int64, length: Int64) {
    self.fd = fd
    data = nil
    position = offset
    left = max(length, 0)
    buffer = .allocate(byteCount: Self.bufferSize, alignment: 16)
  }

  /// For trying decoders on bytes in memory.
  init(data: Data) {
    fd = -1
    self.data = data
    position = 0
    left = Int64(data.count)
    buffer = .allocate(byteCount: Self.bufferSize, alignment: 16)
  }

  deinit { buffer.deallocate() }

  /// Whether everything that may be read was.
  var isAtEnd: Bool {
    if start < end || !returned.isEmpty { return false }
    return left == 0
  }

  /// Bytes in the buffer, or nothing at the end. Throws if the file can't be read.
  private func fill() throws {
    guard start == end, left > 0 else { return }
    let wanted = Int(min(Int64(Self.bufferSize), left))
    var count = 0
    if let data {
      let from = Int(position)
      data.withUnsafeBytes { source in
        _ = memcpy(buffer.baseAddress!, source.baseAddress! + from, wanted)
      }
      count = wanted
    } else {
      while true {
        let read = pread(fd, buffer.baseAddress!, wanted, off_t(position))
        if read < 0, errno == EINTR { continue }
        guard read > 0 else { throw ArchiveProblem.damaged }
        count = read
        break
      }
    }
    position += Int64(count)
    left -= Int64(count)
    start = 0
    end = count
  }

  /// The next byte, or -1 at the end.
  @inline(__always)
  func next() throws -> Int {
    if !returned.isEmpty {
      consumed += 1
      return Int(returned.removeLast())
    }
    if start == end {
      try fill()
      if start == end { return -1 }
    }
    let byte = buffer[start]
    start += 1
    consumed += 1
    return Int(byte)
  }

  func byte() throws -> UInt8 {
    let value = try next()
    guard value >= 0 else { throw ArchiveProblem.damaged }
    return UInt8(value)
  }

  /// Exactly this many bytes, for headers.
  func bytes(_ count: Int) throws -> [UInt8] {
    var result: [UInt8] = []
    result.reserveCapacity(count)
    for _ in 0..<count { try result.append(byte()) }
    return result
  }

  /// Up to `target.count` bytes; 0 only at the end.
  func read(into target: UnsafeMutableRawBufferPointer) throws -> Int {
    guard !target.isEmpty else { return 0 }
    if !returned.isEmpty {
      target[0] = returned.removeLast()
      consumed += 1
      return 1
    }
    if start == end { try fill() }
    let count = min(end - start, target.count)
    guard count > 0 else { return 0 }
    _ = memcpy(target.baseAddress!, buffer.baseAddress! + start, count)
    start += count
    consumed += Int64(count)
    return count
  }

  func skip(_ count: Int64) throws {
    var rest = count
    while rest > 0, !returned.isEmpty {
      returned.removeLast()
      consumed += 1
      rest -= 1
    }
    while rest > 0 {
      if start == end {
        // Without reading what isn't needed.
        if left >= rest {
          position += rest
          left -= rest
          consumed += rest
          return
        }
        try fill()
        guard start < end else { throw ArchiveProblem.damaged }
      }
      let step = Int(min(Int64(end - start), rest))
      start += step
      consumed += Int64(step)
      rest -= Int64(step)
    }
  }

  /// Takes back bytes that a decoder read ahead but that belong to what comes next, in the order they were read.
  func giveBack(_ bytes: [UInt8]) {
    returned.append(contentsOf: bytes.reversed())
    consumed -= Int64(bytes.count)
  }
}

/// Little-endian numbers in headers.
extension Array where Element == UInt8 {
  func uint16(at offset: Int) -> UInt16 { UInt16(self[offset]) | UInt16(self[offset + 1]) << 8 }
  func uint32(at offset: Int) -> UInt32 { UInt32(uint16(at: offset)) | UInt32(uint16(at: offset + 2)) << 16 }
  func uint64(at offset: Int) -> UInt64 { UInt64(uint32(at: offset)) | UInt64(uint32(at: offset + 4)) << 32 }
}
