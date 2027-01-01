import Foundation

/// Cuts what a converter writes, a fragmented MP4 as it comes, into the parts of a playlist (HLS with MP4 parts): its beginning
/// (`ftyp` and `moov`, "init.mp4") and then parts of a few seconds, each of whole `moof` and `mdat` pieces, starting where a
/// picture can start on its own. Its length comes from the pieces themselves. What a converter writes depends on a stranger's
/// file, so every box has a size limit, and what can't be read ends it.
struct ConvertedParts {
  struct Part: Sendable, Hashable {
    let data: Data
    /// In seconds.
    let length: Double
  }

  enum Problem: Error, Equatable {
    case unreadable
    case tooLarge
  }

  struct Limits: Sendable, Hashable {
    /// A part is at least this long, unless it's the last.
    var partLength = 4.0
    /// It's cut at the next piece anyway, so that a part with its last piece of about two seconds stays shorter than the
    /// playlist's target length (`RemoteConversion.targetLength`).
    var longest = 7.5
    var largestPart = 24 << 20
    var largestBox = 32 << 20
    /// The beginning, which describes the tracks.
    var largestBeginning = 1 << 20
  }

  /// The track that tells the time: the picture's, or the sound's if there's none.
  private struct Clock: Hashable {
    var track: UInt32
    var scale: Double
    var duration: UInt32
    var flags: UInt32
  }

  let limits: Limits
  private(set) var beginning: Data?
  private var head = Data()
  private var clock: Clock?
  /// What came of a box that isn't complete yet.
  private var pending: [UInt8] = []
  private var part = Data()
  private var partTime = 0.0
  private var hasPiece = false

  init(limits: Limits = Limits()) { self.limits = limits }

  /// Takes the next bytes, and gives back the parts that are complete with them.
  mutating func add(_ data: Data) throws(Problem) -> [Part] {
    pending.append(contentsOf: data)
    var finished: [Part] = []
    var position = 0
    // Taken out of `pending` for a while, so that reading it copies nothing.
    let bytes = pending
    pending = []
    defer { pending = position == 0 ? bytes : position >= bytes.count ? [] : Array(bytes[position...]) }
    while let (type, size, header) = try Self.box(bytes, at: position, limit: limits.largestBox), bytes.count - position >= size {
      let payload = position + header..<position + size
      switch type {
      case "ftyp", "moov":
        guard clock == nil else { break }
        head.append(contentsOf: bytes[position..<position + size])
        guard head.count <= limits.largestBeginning else { throw .tooLarge }
        if type == "moov" {
          guard let found = Self.clock(bytes, payload) else { throw .unreadable }
          clock = found
          beginning = head
        }
      case "moof":
        guard let clock else { throw .unreadable }
        let piece = Self.piece(bytes, payload, clock)
        if hasPiece, !part.isEmpty, partTime >= limits.partLength && piece.isKeyframe || partTime >= limits.longest || part.count >= limits.largestPart {
          finished.append(Part(data: part, length: max(partTime, 0.1)))
          part = Data()
          partTime = 0
        }
        part.append(contentsOf: bytes[position..<position + size])
        partTime += piece.length
        hasPiece = true
      case "mdat":
        // The samples of the piece before it; without one, they belong to nothing.
        if hasPiece { part.append(contentsOf: bytes[position..<position + size]) }
      default:
        // Such as "free", "styp" or "sidx", which the parts don't need.
        break
      }
      guard part.count <= limits.largestPart + limits.largestBox else { throw .tooLarge }
      position += size
    }
    return finished
  }

  /// The last part, once nothing more comes.
  mutating func finish() -> Part? {
    defer {
      part = Data()
      partTime = 0
    }
    return part.isEmpty ? nil : Part(data: part, length: max(partTime, 0.1))
  }

  // MARK: Reading an MP4

  /// The box at a position: its type, whole size and the size of its header, or nil until all of the header is there.
  static func box(_ bytes: [UInt8], at position: Int, limit: Int) throws(Problem) -> (type: String, size: Int, header: Int)? {
    guard position + 8 <= bytes.count else { return nil }
    let short = integer(bytes, position, 4) ?? 0
    let type = String(decoding: bytes[position + 4..<position + 8], as: UTF8.self)
    var size = Int(short), header = 8
    if short == 1 {
      guard position + 16 <= bytes.count else { return nil }
      guard let long = integer(bytes, position + 8, 8), long <= UInt64(limit) else { throw .tooLarge }
      size = Int(long)
      header = 16
    }
    // A size of 0 would mean "up to the end", which a stream doesn't have.
    guard size >= header else { throw .unreadable }
    guard size <= limit else { throw .tooLarge }
    return (type, size, header)
  }

  static func integer(_ bytes: [UInt8], _ offset: Int, _ count: Int) -> UInt64? {
    guard offset >= 0, count > 0, count <= 8, offset <= bytes.count - count else { return nil }
    return bytes[offset..<offset + count].reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
  }

  private static func u32(_ bytes: [UInt8], _ offset: Int, within range: Range<Int>) -> UInt32? {
    guard offset >= range.lowerBound, offset + 4 <= range.upperBound else { return nil }
    return integer(bytes, offset, 4).map { UInt32(truncatingIfNeeded: $0) }
  }

  /// The boxes of a type inside a range, by their contents.
  static func inside(_ bytes: [UInt8], _ range: Range<Int>, _ type: String) -> [Range<Int>] {
    var result: [Range<Int>] = []
    var position = range.lowerBound
    while position + 8 <= range.upperBound, result.count < 64 {
      guard let short = integer(bytes, position, 4) else { break }
      var size = Int(short), header = 8
      if short == 1 {
        guard let long = integer(bytes, position + 8, 8), long <= UInt64(range.upperBound - position) else { break }
        size = Int(long)
        header = 16
      }
      guard size >= header, size <= range.upperBound - position else { break }
      if String(decoding: bytes[position + 4..<position + 8], as: UTF8.self) == type { result.append(position + header..<position + size) }
      position += size
    }
    return result
  }

  private static func clock(_ bytes: [UInt8], _ movie: Range<Int>) -> Clock? {
    var result: Clock?
    let extras = inside(bytes, movie, "mvex").first.map { inside(bytes, $0, "trex") } ?? []
    for track in inside(bytes, movie, "trak") {
      guard let header = inside(bytes, track, "tkhd").first, let media = inside(bytes, track, "mdia").first,
        let times = inside(bytes, media, "mdhd").first, let handler = inside(bytes, media, "hdlr").first,
        let headerVersion = integer(bytes, header.lowerBound, 1), let timesVersion = integer(bytes, times.lowerBound, 1),
        let id = u32(bytes, header.lowerBound + (headerVersion == 1 ? 20 : 12), within: header),
        let scale = u32(bytes, times.lowerBound + (timesVersion == 1 ? 20 : 12), within: times), scale > 0,
        let kind = u32(bytes, handler.lowerBound + 8, within: handler)
      else { continue }
      // "vide" and "soun".
      let isPicture = kind == 0x7669_6465
      guard isPicture || kind == 0x736F_756E, isPicture || result == nil else { continue }
      let defaults = extras.first { u32(bytes, $0.lowerBound + 4, within: $0) == id }
      result = Clock(
        track: id, scale: Double(scale), duration: defaults.flatMap { u32(bytes, $0.lowerBound + 12, within: $0) } ?? 0,
        flags: defaults.flatMap { u32(bytes, $0.lowerBound + 20, within: $0) } ?? 0)
      if isPicture { break }
    }
    return result
  }

  /// How long a piece is on the clock's track, and whether its first picture can be shown on its own. A piece without the
  /// clock's track counts as nothing.
  private static func piece(_ bytes: [UInt8], _ range: Range<Int>, _ clock: Clock) -> (length: Double, isKeyframe: Bool) {
    for track in inside(bytes, range, "traf") {
      guard let header = inside(bytes, track, "tfhd").first, u32(bytes, header.lowerBound + 4, within: header) == clock.track,
        let given = u32(bytes, header.lowerBound, within: header)
      else { continue }
      var duration = clock.duration, flags = clock.flags
      var position = header.lowerBound + 8 + (given & 0x1 != 0 ? 8 : 0) + (given & 0x2 != 0 ? 4 : 0)
      if given & 0x8 != 0 {
        duration = u32(bytes, position, within: header) ?? duration
        position += 4
      }
      if given & 0x10 != 0 { position += 4 }
      if given & 0x20 != 0 { flags = u32(bytes, position, within: header) ?? flags }
      var total: UInt64 = 0
      var first: UInt32?
      for run in inside(bytes, track, "trun") {
        guard let fields = u32(bytes, run.lowerBound, within: run).map({ $0 & 0xFF_FFFF }), let count = u32(bytes, run.lowerBound + 4, within: run) else { continue }
        var at = run.lowerBound + 8 + (fields & 0x1 != 0 ? 4 : 0)
        var own: UInt32?
        if fields & 0x4 != 0 {
          own = u32(bytes, at, within: run)
          at += 4
        }
        let hasDuration = fields & 0x100 != 0, hasSize = fields & 0x200 != 0, hasFlags = fields & 0x400 != 0, hasShift = fields & 0x800 != 0
        let each = (hasDuration ? 4 : 0) + (hasSize ? 4 : 0) + (hasFlags ? 4 : 0) + (hasShift ? 4 : 0)
        // As many samples as the box has room for, whatever it claims.
        let room = each == 0 ? Int(count) : min(Int(count), max(run.upperBound - at, 0) / each)
        if first == nil {
          first = own ?? (hasFlags && room > 0 ? u32(bytes, at + (hasDuration ? 4 : 0) + (hasSize ? 4 : 0), within: run) : nil) ?? flags
        }
        if hasDuration {
          for index in 0..<room { total += UInt64(u32(bytes, at + index * each, within: run) ?? 0) }
        } else {
          total += UInt64(min(count, 1 << 24)) * UInt64(duration)
        }
      }
      // "sample_is_non_sync_sample".
      return (Double(total) / clock.scale, (first ?? flags) & 0x1_0000 == 0)
    }
    return (0, false)
  }
}
