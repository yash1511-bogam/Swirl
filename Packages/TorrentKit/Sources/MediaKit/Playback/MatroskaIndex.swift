#if os(macOS)
import Foundation

/// Where the pictures in an MKV or WebM can start: its own list of them, read without reading the rest of the file.
struct MatroskaIndex: Sendable, Equatable {
  /// In seconds, in order.
  var keyframes: [Double] = []
  var duration: Double?

  /// Reads part of the file: from an offset, up to a number of bytes.
  typealias Reader = @Sendable (Int64, Int) async throws -> Data

  /// Nil if it's another kind of file, or has no such list.
  init?(_ read: @escaping Reader) async throws {
    let start = try await read(0, 65_536)
    guard let head = Self.element(start, 0), head.id == 0x1A45_DFA3, let segment = Self.element(start, head.end), segment.id == 0x1853_8067 else { return nil }
    // Everything in it is found by its distance from here.
    let origin = Int64(segment.body)
    var cues: Int64?, info: Int64?, tracks: Int64?
    var position = segment.body
    while let part = Self.element(start, position) {
      let offset = Int64(position)
      switch part.id {
      case 0x114D_9B74:
        for seek in Self.children(start, part) where seek.id == 0x4DBB {
          let fields = Self.children(start, seek)
          guard let id = fields.first(where: { $0.id == 0x53AB }), let place = fields.first(where: { $0.id == 0x53AC }) else { continue }
          // It can say anything. No file is as large as this.
          let distance = Self.integer(start, place)
          guard distance < 1 << 60 else { continue }
          let target = origin + Int64(distance)
          switch Self.integer(start, id) {
          case 0x1C53_BB6B: cues = target
          case 0x1549_A966: info = target
          case 0x1654_AE6B: tracks = target
          default: break
          }
        }
      case 0x1549_A966: info = offset
      case 0x1654_AE6B: tracks = offset
      case 0x1C53_BB6B: cues = offset
      default: break
      }
      // The pictures and sound start here.
      if part.id == 0x1F43_B675 || part.size == nil { break }
      position = part.end
    }
    guard let cues, let info, let tracks else { return nil }

    let (details, about) = try await Self.whole(info, read)
    var unit = 0.001
    for field in Self.children(details, about) {
      if field.id == 0x2AD7B1 { unit = Double(Self.integer(details, field)) / 1_000_000_000 }
      if field.id == 0x4489 { duration = Self.number(details, field) }
    }
    duration = duration.map { $0 * unit }.flatMap { MediaShape.isLength($0) ? $0 : nil }

    let (list, all) = try await Self.whole(tracks, read)
    let film = Self.children(list, all).filter { $0.id == 0xAE }.map { Self.children(list, $0) }.first { track in
      track.contains { $0.id == 0x83 && Self.integer(list, $0) == 1 }
    }
    guard let number = film?.first(where: { $0.id == 0xD7 }).map({ Self.integer(list, $0) }) else { return nil }

    let (points, table) = try await Self.whole(cues, read)
    for point in Self.children(points, table) where point.id == 0xBB {
      let fields = Self.children(points, point)
      guard let time = fields.first(where: { $0.id == 0xB3 }) else { continue }
      let isFilm = fields.contains { place in
        place.id == 0xB7 && Self.children(points, place).contains { $0.id == 0xF7 && Self.integer(points, $0) == number }
      }
      let moment = Double(Self.integer(points, time)) * unit
      if isFilm, moment == 0 || MediaShape.isLength(moment) { keyframes.append(moment) }
    }
    keyframes = Set(keyframes).sorted()
    guard keyframes.count > 1 else { return nil }
  }

  // MARK: Elements

  private struct Element {
    var id: UInt64
    var body: Int
    /// Nil if it goes on until something else starts, as in a recording.
    var size: Int?
    var end: Int { body + (size ?? 0) }
  }

  /// All of an element that starts at an offset in the file.
  private static func whole(_ offset: Int64, _ read: Reader) async throws -> (Data, Element) {
    let start = try await read(offset, 4_096)
    guard let element = element(start, 0), let size = element.size, size < 32 * 1_048_576 else { throw MediaError.unavailable }
    if element.end <= start.count { return (start, element) }
    return (try await read(offset, element.body + size), element)
  }

  private static func element(_ data: Data, _ offset: Int) -> Element? {
    guard let id = variable(data, offset, keepingMark: true), let size = variable(data, offset + id.length, keepingMark: false) else { return nil }
    let isOpen = size.value == (1 << (7 * UInt64(size.length))) - 1
    guard isOpen || size.value < UInt64(Int.max) / 2 else { return nil }
    return Element(id: id.value, body: offset + id.length + size.length, size: isOpen ? nil : Int(size.value))
  }

  private static func children(_ data: Data, _ parent: Element) -> [Element] {
    var result: [Element] = [], position = parent.body
    let end = min(parent.end, data.count)
    while position < end, let child = element(data, position), child.size != nil {
      if child.end <= end { result.append(child) }
      position = child.end
    }
    return result
  }

  /// A number whose first bits say how long it is.
  private static func variable(_ data: Data, _ offset: Int, keepingMark: Bool) -> (value: UInt64, length: Int)? {
    guard offset >= 0, offset < data.count else { return nil }
    let first = data[data.startIndex + offset], length = first.leadingZeroBitCount + 1
    guard length <= 8, offset + length <= data.count else { return nil }
    var value = UInt64(keepingMark ? first : first & (0xFF >> UInt8(length)))
    for index in 1..<max(length, 1) { value = value << 8 | UInt64(data[data.startIndex + offset + index]) }
    return (value, length)
  }

  private static func integer(_ data: Data, _ element: Element) -> UInt64 {
    data[data.startIndex + element.body..<data.startIndex + element.end].suffix(8).reduce(0) { $0 << 8 | UInt64($1) }
  }

  private static func number(_ data: Data, _ element: Element) -> Double? {
    switch element.size {
    case 4: Double(Float(bitPattern: UInt32(truncatingIfNeeded: integer(data, element))))
    case 8: Double(bitPattern: integer(data, element))
    default: nil
    }
  }
}
#endif
