#if os(macOS)
import Foundation

/// Sorts what FFmpeg writes into the parts of a playlist. It comes as an MP4 in small pieces, each of which says when it's shown.
struct SegmentSorter {
  /// When each part begins, in seconds.
  let cuts: [Double]
  /// Whether the parts begin with pictures that can start on their own. Otherwise they only go by the time.
  let followsKeyframes: Bool
  private(set) var beginning: Data?
  /// The part that's being put together.
  private(set) var index: Int
  private var part = Data()
  private var pending = Data()
  private var head = Data()
  private var clock: (track: Int, scale: Double, flags: Int)?
  /// FFmpeg can begin a little early. Until the first part really starts, everything is left out: the player takes a part's
  /// first picture for the one that belongs at its start.
  private var hasBegun = false

  init(cuts: [Double], followsKeyframes: Bool, startingAt index: Int) {
    self.cuts = cuts
    self.followsKeyframes = followsKeyframes
    self.index = index
  }

  /// Takes the next bytes, and gives back the parts that are complete with them.
  mutating func add(_ data: Data) -> [(index: Int, data: Data)] {
    pending += data
    var finished: [(Int, Data)] = []
    var position = pending.startIndex
    while let (type, size) = Self.box(pending, position), pending.endIndex - position >= size {
      let box = pending[position..<position + size]
      switch type {
      case "ftyp", "moov":
        if clock == nil { head += box }
        if type == "moov" {
          clock = Self.clock(Data(box))
          beginning = head
        }
      case "moof":
        if let next = place(of: Data(box)), next > index || next == index && !hasBegun {
          if !part.isEmpty { finished.append((index, part)) }
          part = Data()
          index = next
          hasBegun = true
        }
        if hasBegun { part += box }
      case "mdat": if hasBegun { part += box }
      default: break
      }
      position += size
    }
    pending = Data(pending[position...])
    return finished
  }

  /// The last part, once there's nothing more to come.
  mutating func finish() -> (index: Int, data: Data)? {
    defer { part = Data() }
    return part.isEmpty ? nil : (index, part)
  }

  /// Which part a piece belongs to. Pieces between two pictures that can start on their own stay with the first one.
  private func place(of piece: Data) -> Int? {
    guard let clock, let begin = Self.begin(piece, clock) else { return nil }
    if followsKeyframes, !begin.isKeyframe { return nil }
    let time = begin.time - PlaybackJob.lead + 0.05
    var low = 0, high = cuts.count
    while low < high {
      let middle = (low + high) / 2
      if cuts[middle] <= time { low = middle + 1 } else { high = middle }
    }
    return low - 1
  }

  // MARK: Reading an MP4

  private static func integer(_ data: Data, _ offset: Int, _ bytes: Int = 4) -> Int {
    guard offset >= data.startIndex, offset + bytes <= data.endIndex else { return 0 }
    return Int(truncatingIfNeeded: data[offset..<offset + bytes].reduce(UInt64(0)) { $0 << 8 | UInt64($1) })
  }

  private static func box(_ data: Data, _ offset: Int) -> (type: String, size: Int)? {
    guard offset + 16 <= data.endIndex else { return nil }
    let short = integer(data, offset), type = String(decoding: data[offset + 4..<offset + 8], as: UTF8.self)
    let size = short == 1 ? integer(data, offset + 8, 8) : short
    return size >= 8 ? (type, size) : nil
  }

  private static func inside(_ data: Data, _ range: Range<Int>, _ type: String) -> [Range<Int>] {
    var result: [Range<Int>] = [], position = range.lowerBound
    while position + 8 <= range.upperBound {
      let size = integer(data, position)
      guard size >= 8, position + size <= range.upperBound else { break }
      if String(decoding: data[position + 4..<position + 8], as: UTF8.self) == type { result.append(position + 8..<position + size) }
      position += size
    }
    return result
  }

  /// The track that tells the time: the picture's, or the sound's if there is none.
  private static func clock(_ data: Data) -> (track: Int, scale: Double, flags: Int)? {
    guard let movie = inside(data, 0..<data.count, "moov").first else { return nil }
    var result: (track: Int, scale: Double, flags: Int)?
    for track in inside(data, movie, "trak") {
      guard let header = inside(data, track, "tkhd").first, let media = inside(data, track, "mdia").first, let times = inside(data, media, "mdhd").first,
        let handler = inside(data, media, "hdlr").first
      else { continue }
      let isPicture = integer(data, handler.lowerBound + 8) == 0x7669_6465  // "vide"
      let id = integer(data, header.lowerBound + (integer(data, header.lowerBound, 1) == 1 ? 20 : 12))
      let scale = integer(data, times.lowerBound + (integer(data, times.lowerBound, 1) == 1 ? 20 : 12))
      guard scale > 0, isPicture || result == nil else { continue }
      let defaults = inside(data, movie, "mvex").first.map { inside(data, $0, "trex") }?.first { integer(data, $0.lowerBound + 4) == id }
      result = (id, Double(scale), defaults.map { integer(data, $0.lowerBound + 20) } ?? 0)
      if isPicture { break }
    }
    return result
  }

  /// When a piece is first shown, and whether it can be shown on its own.
  private static func begin(_ data: Data, _ clock: (track: Int, scale: Double, flags: Int)) -> (time: Double, isKeyframe: Bool)? {
    guard let piece = inside(data, 0..<data.count, "moof").first else { return nil }
    for track in inside(data, piece, "traf") {
      guard let header = inside(data, track, "tfhd").first, integer(data, header.lowerBound + 4) == clock.track,
        let start = inside(data, track, "tfdt").first, let run = inside(data, track, "trun").first
      else { continue }
      var flags = clock.flags
      let given = integer(data, header.lowerBound) & 0xFF_FFFF
      if given & 0x20 != 0 {
        let skipped = (given & 0x1 != 0 ? 8 : 0) + (given & 0x2 != 0 ? 4 : 0) + (given & 0x8 != 0 ? 4 : 0) + (given & 0x10 != 0 ? 4 : 0)
        flags = integer(data, header.lowerBound + 8 + skipped)
      }
      let time = integer(data, start.lowerBound, 1) == 1 ? integer(data, start.lowerBound + 4, 8) : integer(data, start.lowerBound + 4)
      let fields = integer(data, run.lowerBound) & 0xFF_FFFF
      var position = run.lowerBound + 8 + (fields & 0x1 != 0 ? 4 : 0)
      let hasOwn = fields & 0x4 != 0
      if hasOwn {
        flags = integer(data, position)
        position += 4
      }
      position += (fields & 0x100 != 0 ? 4 : 0) + (fields & 0x200 != 0 ? 4 : 0)
      if fields & 0x400 != 0 {
        if !hasOwn { flags = integer(data, position) }
        position += 4
      }
      let shift = fields & 0x800 != 0 ? Int(Int32(truncatingIfNeeded: integer(data, position))) : 0
      return ((Double(time) + Double(shift)) / clock.scale, flags & 0x1_0000 == 0)
    }
    return nil
  }
}
#endif
