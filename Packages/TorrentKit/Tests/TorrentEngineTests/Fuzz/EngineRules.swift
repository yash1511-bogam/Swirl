import Foundation
@testable import TorrentCore
@testable import TorrentEngine

extension EngineFuzz {
  // MARK: Feed rules

  /// What a feed's rules make of the titles strangers write: a title pattern of the first line, any of the input's
  /// lines as titles, and each title read as a release. A pattern is refused or runs within its budget; one that only names
  /// letters and digits finds exactly the titles that have them; and a release's numbers are numbers a release can have,
  /// and an episode where a series begins reads back from its own title.
  static func feedRule(_ input: Data) throws {
    let lines = String(decoding: input, as: UTF8.self).split(separator: "\n", omittingEmptySubsequences: false).prefix(64).map(String.init)
    guard let source = lines.first else { return }
    let pattern = try? TitlePattern(source)
    let literal = source.unicodeScalars.allSatisfy { $0.isASCII && ($0.properties.isAlphabetic || ("0"..."9").contains($0)) } ? source.lowercased() : nil
    for title in lines.dropFirst() {
      if let pattern, let found = pattern.matches(title), let literal, title.unicodeScalars.allSatisfy(\.isASCII), found != title.lowercased().contains(literal) {
        throw Violation("the pattern \(source) said \(found) for \"\(title)\"")
      }
      let release = ReleaseName(title)
      guard release.show.count <= ReleaseName.maximumLength, release.year.map({ (1900...2100).contains($0) }) ?? true,
        release.resolution.map({ $0 > 0 }) ?? true, release.version >= 0
      else { throw Violation("\"\(title)\" was read as \(release)") }
      switch release.episode {
      case .episodes(let season, let first, let last)?:
        guard first >= 0, last >= 0, (season ?? 0) >= 0 else { throw Violation("\"\(title)\" was read as episodes \(first)–\(last) of season \(season ?? -1)") }
      case .seasons(let first, let last)?:
        guard first >= 0, last >= 0 else { throw Violation("\"\(title)\" was read as seasons \(first)–\(last)") }
      case .date(let year, let month, let day)?:
        guard (1...12).contains(month), (1...31).contains(day), year > 0 else { throw Violation("\"\(title)\" was read as \(year)-\(month)-\(day)") }
      case .part(let number)?:
        guard number >= 0 else { throw Violation("\"\(title)\" was read as part \(number)") }
      case nil:
        break
      }
      // Written as people see it, a start reads back, for numbers that titles have.
      if let start = SeriesStart(title), start.isSmall, SeriesStart(start.title) != start { throw Violation("where a series begins, \(start.title), doesn't read back") }
      _ = (ReleaseName.key(title), release.summary)
    }
  }

  static var ruleSeeds: [Data] {
    [
      "(?i)^show\\.name\\.s(\\d{2})e(\\d{2}).*(1080p|720p)\nShow.Name.S03E01.1080p.WEB-DL.x265-GRP\n[Group] Show Name - 12v2 [1080p][HEVC]\nShow 2024-03-01 720p",
      "sintel\nSintel.2010.2160p.UHD.BluRay.HDR.x265\nTears of Steel S01E01-E03 PROPER\nШоу / Show - Сезон 2 [S02] 1080p\n第12話 720p",
      "(a+)+$\n" + String(repeating: "a", count: 400) + "!",
      "((((((((((x*)*)*)*)*)*)*)*)*)*){1000}\nxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx",
      "a{1000}{1000}\n(?<=x)y\n\\1(a)\n[z-a]\nShow S99E999999999999",
    ].map { Data($0.utf8) }
  }

  // MARK: Web seeds

  /// A web seed's answer as it arrives, in pieces whose sizes the input says, cut into the blocks of a stretch whose lengths
  /// it says too (BlockCutter). The blocks come out in order, each with its own length and the bytes that arrived for it, and
  /// whatever comes beyond the stretch says that the answer doesn't fit.
  static func webSeed(_ input: Data) throws {
    var bytes = Bytes(input)
    var offset = 0
    let blocks = (0..<(1 + bytes.number(below: 16))).map { index -> BlockRequest in
      let length = 1 + bytes.number(below: 20_000)
      defer { offset += length }
      return BlockRequest(piece: index / 4, offset: offset, length: length)
    }
    let total = blocks.reduce(0) { $0 + $1.length }
    var cutter = BlockCutter(blocks)
    var stream = Data(), given: [(BlockRequest, Data)] = [], fits = true
    while !bytes.isEmpty, fits {
      let count = bytes.number(below: 30_000)
      let chunk = bytes.bytes(count)
      stream += chunk
      let (done, isFitting) = cutter.take(chunk)
      given += done
      fits = isFitting
      if !fits, stream.count <= total { throw Violation("\(stream.count) bytes of \(total) didn't fit") }
    }
    if fits, stream.count > total { throw Violation("\(stream.count) bytes fit a stretch of \(total)") }
    var start = 0
    for (index, (request, data)) in given.enumerated() {
      guard index < blocks.count, request == blocks[index], data.count == request.length, data == stream.dropFirst(start).prefix(request.length) else {
        throw Violation("block \(index) came out wrong")
      }
      start += request.length
    }
    guard cutter.next == given.count else { throw Violation("\(given.count) blocks were given, and the cutter is at \(cutter.next)") }
    guard cutter.isComplete == (given.count == blocks.count) else { throw Violation("a stretch was called complete after \(given.count) of \(blocks.count) blocks") }
  }

  static var webSeedSeeds: [Data] {
    [
      Data([0, 3, 0x3E, 0x80, 0x3E, 0x80, 0x00, 0x10, 0x00, 0x01]) + Data(repeating: 7, count: 300),
      Data([0, 0, 0, 99, 0, 50]) + Data(repeating: 1, count: 50) + Data([0, 60]) + Data(repeating: 2, count: 60),
    ]
  }

  // MARK: Diagnostics

  /// The report someone sends themselves (DiagnosticsRedaction), made of the engine's own values with strangers' text in
  /// every place it can be: a peer's address, a link's name and trackers, a torrent's name and files, a feed's titles,
  /// a router's name. No line of it has any of that text.
  static func diagnostics(_ input: Data) throws {
    let letters = String(String(decoding: input, as: UTF8.self).filter { ("a"..."z").contains($0) }.prefix(12))
    let name = "Zq" + letters + "Qz"
    let link = (try? MagnetLink("magnet:?xt=urn:btih:\(String(repeating: "ab", count: 20))&dn=\(name)&tr=udp://\(name).example:1&x.pe=10.0.0.1:1"))
    let torrent = Data("d4:infod5:filesld6:lengthi1e4:pathl\(name.utf8.count):\(name)eee4:name\(name.utf8.count):\(name)12:piece lengthi16384e6:pieces20:".utf8)
      + Data(repeating: 1, count: 20) + Data("ee".utf8)
    let info = try? Metainfo(data: torrent).info
    let router = RouterURL(host: "192.168.1.1", port: 80, path: "/\(name)")
    let values: [Any] = [
      PeerAddress(host: name, port: 6881), link as Any, info as Any, router, HolepunchMessage.rendezvous(PeerAddress(host: "203.0.113.5", port: 1)) as Any,
      ReleaseName("\(name) S01E02 1080p"), [name: 1], (name, 7), Optional(name) as Any, URL(string: "https://\(name).example/") as Any,
      SeriesStart.episode(season: 1, episode: 2), Data(name.utf8),
    ]
    for value in values {
      for line in DiagnosticsRedaction.lines(of: value, prefix: "fuzz") where line.lowercased().contains(name.lowercased()) {
        throw Violation("the report said \"\(line)\"")
      }
    }
  }

  static var diagnosticsSeeds: [Data] { ["anna", "secretname", "a", ""].map { Data($0.utf8) } }
}

extension SeriesStart {
  /// Seasons and episodes below a thousand, or a date: what titles write.
  fileprivate var isSmall: Bool {
    switch self {
    case .episode(let season, let episode): season < 1_000 && episode < 1_000
    case .date: true
    }
  }
}
