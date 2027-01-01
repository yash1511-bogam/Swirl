import Foundation

/// Whoever takes the entries of an archive: `UnpackWriter`, which checks every name and every limit.
protocol EntrySink: AnyObject {
  /// A file starts. False leaves it out, and what it holds then goes nowhere.
  func beginFile(_ path: String, size: Int64?) throws -> Bool
  func write(_ bytes: UnsafeRawBufferPointer) throws
  func endFile() throws
  func directory(_ path: String) throws
  /// Something that isn't unpacked, such as a link.
  func leaveOut(_ reason: LeftOut)
}

/// What an archive had that wasn't unpacked, and why.
public enum LeftOut: String, Sendable, Codable, CaseIterable {
  /// Links, which could lead anywhere.
  case link
  /// A path that leads out of the folder it's unpacked into.
  case outside
  /// Devices, pipes and the like.
  case special
  /// Packed in a way Swirl doesn't read, such as with a password.
  case unreadable
}

/// Reads tar (POSIX ustar, pax and GNU) as it comes out of a decoder, a part at a time.
final class TarParser {
  private unowned let sink: any EntrySink
  private var header = [UInt8](repeating: 0, count: 512)
  private var filled = 0
  private var state = State.header
  /// Names and sizes that pax and GNU headers give the next entry.
  private var longName: String?
  private var paxPath: String?
  private var paxSize: Int64?
  private var sawZeros = false
  private(set) var entries = 0

  private enum State {
    case header
    /// What an entry holds, and the zeros after it up to the next 512 bytes.
    case content(left: Int64, padding: Int, isFile: Bool)
    /// A header for the next entry, collected before it's read.
    case meta(kind: UInt8, left: Int, padding: Int, data: [UInt8])
    case end
  }

  /// Longer names and pax headers than this are made to take memory.
  static let maximumMeta = 64 * 1024

  init(sink: any EntrySink) { self.sink = sink }

  func feed(_ input: UnsafeRawBufferPointer) throws {
    var offset = 0
    while offset < input.count {
      switch state {
      case .end: return
      case .header:
        let take = min(512 - filled, input.count - offset)
        for index in 0..<take { header[filled + index] = input[offset + index] }
        filled += take
        offset += take
        if filled == 512 {
          filled = 0
          try readHeader()
        }
      case .content(var left, var padding, let isFile):
        if left > 0 {
          let take = Int(min(left, Int64(input.count - offset)))
          if isFile { try sink.write(UnsafeRawBufferPointer(rebasing: input[offset..<offset + take])) }
          left -= Int64(take)
          offset += take
          if left == 0, isFile { try sink.endFile() }
        } else {
          let take = min(padding, input.count - offset)
          padding -= take
          offset += take
        }
        state = left == 0 && padding == 0 ? .header : .content(left: left, padding: padding, isFile: isFile)
      case .meta(let kind, var left, var padding, var data):
        if left > 0 {
          let take = min(left, input.count - offset)
          data.append(contentsOf: input[offset..<offset + take])
          left -= take
          offset += take
        } else {
          let take = min(padding, input.count - offset)
          padding -= take
          offset += take
        }
        if left == 0, padding == 0 {
          state = .header
          try readMeta(kind, data)
        } else {
          state = .meta(kind: kind, left: left, padding: padding, data: data)
        }
      }
    }
  }

  /// At the end of what was packed. Anything cut short means the archive is damaged.
  func finish() throws {
    switch state {
    case .end: return
    case .header where filled == 0: return
    default: throw ArchiveProblem.damaged
    }
  }

  private func readHeader() throws {
    if header.allSatisfy({ $0 == 0 }) {
      // Two blocks of zeros end it. Some tools write only one.
      if sawZeros { state = .end }
      sawZeros = true
      return
    }
    sawZeros = false
    guard Self.checksumMatches(header) else { throw ArchiveProblem.damaged }
    let type = header[156]
    guard let size = Self.number(header[124..<136]) else { throw ArchiveProblem.damaged }
    let padding = Int((512 - size % 512) % 512)
    switch type {
    case UInt8(ascii: "L"), UInt8(ascii: "x"), UInt8(ascii: "K"), UInt8(ascii: "g"):
      guard size <= Int64(Self.maximumMeta) else { throw ArchiveProblem.damaged }
      state = .meta(kind: type, left: Int(size), padding: padding, data: [])
      if size == 0 {
        state = .header
        try readMeta(type, [])
      }
      return
    default: break
    }
    entries += 1
    let path = name()
    let length = paxSize ?? size
    longName = nil
    paxPath = nil
    paxSize = nil
    var isFile = false
    switch type {
    case 0, UInt8(ascii: "0"), UInt8(ascii: "7"):
      isFile = try sink.beginFile(path, size: length)
      if isFile, length == 0 {
        try sink.endFile()
        isFile = false
      }
    case UInt8(ascii: "5"): try sink.directory(path)
    case UInt8(ascii: "1"), UInt8(ascii: "2"): sink.leaveOut(.link)
    case UInt8(ascii: "3"), UInt8(ascii: "4"), UInt8(ascii: "6"): sink.leaveOut(.special)
    // Sparse files, volume labels and the parts of archives that span several files.
    default: sink.leaveOut(.unreadable)
    }
    let dataPadding = Int((512 - length % 512) % 512)
    state = length == 0 ? .header : .content(left: length, padding: dataPadding, isFile: isFile)
  }

  private func name() -> String {
    if let paxPath { return paxPath }
    if let longName { return longName }
    let name = Self.text(header[0..<100])
    // Only POSIX ustar has a prefix there. GNU keeps other things in that place.
    let isPOSIX = Array(header[257..<263]) == Array("ustar\0".utf8)
    let prefix = isPOSIX ? Self.text(header[345..<500]) : ""
    return prefix.isEmpty ? name : prefix + "/" + name
  }

  private func readMeta(_ kind: UInt8, _ data: [UInt8]) throws {
    switch kind {
    case UInt8(ascii: "L"): longName = Self.text(data[...])
    case UInt8(ascii: "x"):
      for (key, value) in Self.paxRecords(data) {
        switch key {
        case "path": paxPath = value
        case "size":
          guard let size = Int64(value), size >= 0 else { throw ArchiveProblem.damaged }
          paxSize = size
        default: break
        }
      }
    default: break
    }
  }

  /// "length key=value\n", one after another.
  static func paxRecords(_ data: [UInt8]) -> [(String, String)] {
    var records: [(String, String)] = []
    var index = 0
    while index < data.count {
      guard let space = data[index...].firstIndex(of: UInt8(ascii: " ")), space - index <= 20,
        let length = Int(String(decoding: data[index..<space], as: UTF8.self)), length > space - index, index + length <= data.count
      else { break }
      let record = data[(space + 1)..<(index + length)]
      if let equals = record.firstIndex(of: UInt8(ascii: "=")) {
        let key = String(decoding: record[record.startIndex..<equals], as: UTF8.self)
        var value = record[(equals + 1)...]
        if value.last == UInt8(ascii: "\n") { value = value.dropLast() }
        records.append((key, String(decoding: value, as: UTF8.self)))
      }
      index += length
    }
    return records
  }

  /// Up to the first zero byte.
  static func text(_ bytes: ArraySlice<UInt8>) -> String {
    let end = bytes.firstIndex(of: 0) ?? bytes.endIndex
    return String(decoding: bytes[bytes.startIndex..<end], as: UTF8.self)
  }

  /// Octal digits, or a binary number when the first bit is set, as GNU tar writes large sizes.
  static func number(_ field: ArraySlice<UInt8>) -> Int64? {
    guard let first = field.first else { return nil }
    if first & 0x80 != 0 {
      guard first == 0x80 else { return nil }
      var value: Int64 = 0
      for byte in field.dropFirst() {
        guard value <= Int64.max >> 9 else { return nil }
        value = value << 8 | Int64(byte)
      }
      return value
    }
    var value: Int64 = 0
    var seen = false
    for byte in field {
      if byte == 0 || byte == UInt8(ascii: " ") {
        if seen { break }
        continue
      }
      guard (UInt8(ascii: "0")...UInt8(ascii: "7")).contains(byte), value <= Int64.max >> 4 else { return nil }
      value = value << 3 | Int64(byte - UInt8(ascii: "0"))
      seen = true
    }
    return value
  }

  /// The sum of the header's bytes with its checksum counted as spaces, which old tools added up with signs.
  static func checksumMatches(_ header: [UInt8]) -> Bool {
    guard let stored = number(header[148..<156]) else { return false }
    var unsigned: Int64 = 0
    var signed: Int64 = 0
    for (index, byte) in header.enumerated() {
      let value = (148..<156).contains(index) ? UInt8(ascii: " ") : byte
      unsigned += Int64(value)
      signed += Int64(Int8(bitPattern: value))
    }
    return stored == unsigned || stored == signed
  }
}
