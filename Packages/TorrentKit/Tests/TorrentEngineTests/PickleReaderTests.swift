import Foundation
import Testing
@testable import TorrentEngine

/// Python's values, for writing pickles the way Python 3 writes them with protocol 2.
indirect enum Py {
  case str(String)
  case int(Int)
  case float(Double)
  case bool(Bool)
  case none
  case list([Py])
  case dict([(String, Py)])
  /// A class's full name, and its instance's dictionary.
  case object(String, [(String, Py)])

  /// As `pickle.dumps(value, protocol=2)` makes it: strings, lists, dictionaries, classes and objects go into the memo
  /// and come from it when they're met again, lists and dictionaries of more than one item are added in one go.
  var protocol2: Data {
    var writer = Protocol2()
    writer.bytes = [0x80, 0x02]
    writer.write(self)
    writer.bytes.append(0x2E)
    return Data(writer.bytes)
  }
}

struct Protocol2 {
  var bytes: [UInt8] = []
  private var memo: [String: Int] = [:]
  private var count = 0

  static func little(_ value: Int, _ size: Int) -> [UInt8] { (0..<size).map { UInt8(truncatingIfNeeded: value >> (8 * $0)) } }

  private mutating func put() {
    bytes += count < 256 ? [0x71, UInt8(count)] : [0x72] + Self.little(count, 4)
    count += 1
  }

  private mutating func get(_ index: Int) { bytes += index < 256 ? [0x68, UInt8(index)] : [0x6A] + Self.little(index, 4) }

  private mutating func remembered(_ key: String) -> Bool {
    guard let index = memo[key] else { return false }
    get(index)
    return true
  }

  private mutating func global(_ name: String) {
    if remembered("class " + name) { return }
    let dot = name.lastIndex(of: ".")!
    bytes += [0x63] + Array(name[..<dot].utf8) + [0x0A] + Array(name[name.index(after: dot)...].utf8) + [0x0A]
    memo["class " + name] = count
    put()
  }

  private mutating func items(_ values: [Py]) {
    if values.count == 1 {
      write(values[0])
      bytes.append(0x61)
    } else if values.count > 1 {
      bytes.append(0x28)
      for value in values { write(value) }
      bytes.append(0x65)
    }
  }

  private mutating func pairs(_ entries: [(String, Py)]) {
    if entries.count == 1 {
      write(.str(entries[0].0))
      write(entries[0].1)
      bytes.append(0x73)
    } else if entries.count > 1 {
      bytes.append(0x28)
      for (key, value) in entries {
        write(.str(key))
        write(value)
      }
      bytes.append(0x75)
    }
  }

  mutating func write(_ value: Py) {
    switch value {
    case .str(let text):
      if remembered("str " + text) { return }
      let utf8 = Array(text.utf8)
      bytes += [0x58] + Self.little(utf8.count, 4) + utf8
      memo["str " + text] = count
      put()
    case .int(let number):
      if (0...255).contains(number) {
        bytes += [0x4B, UInt8(number)]
      } else if (0...65535).contains(number) {
        bytes += [0x4D] + Self.little(number, 2)
      } else if (Int(Int32.min)...Int(Int32.max)).contains(number) {
        bytes += [0x4A] + Self.little(number, 4)
      } else {
        bytes += [0x8A, 8] + Self.little(number, 8)
      }
    case .float(let number): bytes += [0x47] + withUnsafeBytes(of: number.bitPattern.bigEndian) { Array($0) }
    case .bool(let flag): bytes.append(flag ? 0x88 : 0x89)
    case .none: bytes.append(0x4E)
    case .list(let values):
      bytes.append(0x5D)
      put()
      items(values)
    case .dict(let entries):
      bytes.append(0x7D)
      put()
      pairs(entries)
    case .object(let name, let state):
      global(name)
      bytes += [0x29, 0x81]
      put()
      write(.dict(state))
      bytes.append(0x62)
    }
  }
}

/// Deluge's state as Python writes it, and pickles made to harm.
@Suite("Pickles")
struct PickleReaderTests {
  static let manager = "deluge.core.torrentmanager.TorrentManagerState"
  static let state = "deluge.core.torrentmanager.TorrentState"

  /// A TorrentState with every attribute that Deluge 2 has, in the order its `__init__` sets them.
  static func torrentState(id: String, savePath: String, magnet: String? = nil, name: String? = nil) -> Py {
    .object(
      state,
      [
        ("torrent_id", .str(id)), ("filename", .str("Album.torrent")),
        ("trackers", .list([.dict([("url", .str("https://tracker.example.org/announce")), ("tier", .int(0))])])), ("storage_mode", .str("sparse")),
        ("paused", .bool(true)), ("save_path", .str(savePath)), ("max_connections", .int(-1)), ("max_upload_slots", .int(-1)),
        ("max_upload_speed", .float(-1)), ("max_download_speed", .float(250)), ("prioritize_first_last", .bool(false)),
        ("sequential_download", .bool(true)), ("file_priorities", .list([.int(4), .int(0), .int(7)])), ("queue", .int(1)), ("auto_managed", .bool(true)),
        ("is_finished", .bool(false)), ("stop_ratio", .float(2.5)), ("stop_at_ratio", .bool(true)), ("remove_at_ratio", .bool(false)),
        ("move_completed", .bool(true)), ("move_completed_path", .str("/home/me/Finished")), ("magnet", magnet.map(Py.str) ?? .none),
        ("owner", .str("localclient")), ("shared", .bool(false)), ("super_seeding", .bool(false)), ("name", name.map(Py.str) ?? .none),
      ])
  }

  @Test func delugeTwo() throws {
    let value = Py.object(
      Self.manager,
      [("torrents", .list([Self.torrentState(id: String(repeating: "ab", count: 20), savePath: "/home/me/Downloads"), Self.torrentState(id: String(repeating: "cd", count: 20), savePath: "/home/me/Downloads", magnet: "magnet:?xt=urn:btih:\(String(repeating: "cd", count: 20))")]))])
    let read = try PickleReader.read(value.protocol2)
    guard case .object(let name, _) = read else {
      Issue.record("Not an object")
      return
    }
    #expect(name == Self.manager)
    let torrents = try #require(read["torrents"]?.items)
    #expect(torrents.count == 2)
    #expect(torrents[0]["torrent_id"]?.text == String(repeating: "ab", count: 20))
    #expect(torrents[0]["save_path"]?.text == "/home/me/Downloads")
    #expect(torrents[0]["paused"]?.flag == true)
    #expect(torrents[0]["max_download_speed"]?.number == 250)
    #expect(torrents[0]["max_connections"]?.integer == -1)
    #expect(torrents[0]["file_priorities"]?.items?.compactMap(\.integer) == [4, 0, 7])
    #expect(torrents[0]["trackers"]?.items?.first?["url"]?.text == "https://tracker.example.org/announce")
    #expect(torrents[0]["magnet"] == PickleValue.none)
    // The second one's keys and its class come from the memo.
    #expect(torrents[1]["magnet"]?.text?.hasPrefix("magnet:?") == true)
    #expect(torrents[1]["stop_ratio"]?.number == 2.5)
  }

  /// Deluge 1.3 ran on Python 2, whose cPickle wrote protocol 0 by default, with old-style classes. Text was bytes there,
  /// and unicode was escaped, with the first 256 characters as raw bytes.
  static func delugeOneState(id: String, savePath: String) -> Data {
    var bytes = Array(
      """
      (ideluge.core.torrentmanager
      TorrentManagerState
      p0
      (dp1
      S'torrents'
      p2
      (lp3
      (ideluge.core.torrentmanager
      TorrentState
      p4
      (dp5
      S'torrent_id'
      p6
      S'\(id)'
      p7
      sS'save_path'
      p8
      S'\(savePath)'
      p9
      sS'paused'
      p10
      I01
      sS'auto_managed'
      p11
      I01
      sS'file_priorities'
      p12
      (lp13
      I1
      aI1
      asS'trackers'
      p14
      (lp15
      (dp16
      S'url'
      p17
      S'http://tracker.example.org/announce'
      p18
      sS'tier'
      p19
      I0
      sasS'max_download_speed'
      p20
      F-1.0
      sS'max_upload_speed'
      p21
      F50.0
      sS'stop_at_ratio'
      p22
      I00
      sS'is_finished'
      p23
      I01
      sS'name'
      p24
      VCaf
      """.utf8)
    bytes += [0xE9] + Array(" \\u2603\np25\nsS'magnet'\np26\nNsbasb.".utf8)
    return Data(bytes)
  }

  @Test func delugeOne() throws {
    let read = try PickleReader.read(Self.delugeOneState(id: String(repeating: "ef", count: 20), savePath: #"C:\\Downloads\\Films"#))
    let torrent = try #require(read["torrents"]?.items?.first)
    #expect(torrent["torrent_id"]?.text == String(repeating: "ef", count: 20))
    #expect(torrent["save_path"]?.text == #"C:\Downloads\Films"#)
    #expect(torrent["paused"]?.flag == true)
    #expect(torrent["max_upload_speed"]?.number == 50)
    #expect(torrent["stop_at_ratio"]?.flag == false)
    #expect(torrent["name"]?.text == "Café ☃")
    #expect(torrent["file_priorities"]?.items?.compactMap(\.integer) == [1, 1])
  }

  /// Python 2's new-style classes, through copy_reg, and Python 3's bytes for protocol 2, through _codecs.
  @Test func newStyleAndBytes() throws {
    let reconstructed = Data(
      "ccopy_reg\n_reconstructor\np0\n(cdeluge.core.torrentmanager\nTorrentState\np1\nc__builtin__\nobject\np2\nNtp3\nRp4\n(dp5\nS'torrent_id'\np6\nS'abc'\np7\nsb."
        .utf8)
    let object = try PickleReader.read(reconstructed)
    #expect(object["torrent_id"]?.text == "abc")
    var bytes: [UInt8] = [0x80, 0x02] + Array("c_codecs\nencode\n".utf8) + [0x71, 0, 0x58, 3, 0, 0, 0, 0xC3, 0xA9, 0x61, 0x71, 1]
    bytes += [0x58, 6, 0, 0, 0] + Array("latin1".utf8) + [0x71, 2, 0x86, 0x71, 3, 0x52, 0x71, 4, 0x2E]
    #expect(try PickleReader.read(Data(bytes)) == .bytes(Data([0xE9, 0x61])))
  }

  @Test(arguments: [
    "cos\nsystem\n(S'echo hi'\ntR.", "cbuiltins\neval\n(S'1'\ntR.", "c__builtin__\nopen\n(S'/etc/passwd'\ntR.", "csubprocess\nPopen\n.",
    "cdeluge.core.torrentmanager\nTorrentState\n)R.", "cdeluge.core.torrent\nTorrent\n)\u{81}.", "P1\n.", "(cos\nsystem\nS'x'\no.",
  ])
  func refusesWhatWouldRunCode(_ text: String) {
    #expect(throws: PickleError.self) { try PickleReader.read(Data(text.utf8)) }
    do {
      _ = try PickleReader.read(Data(text.utf8))
    } catch let error as PickleError {
      if case .forbidden = error {} else { Issue.record("\(text) was \(error), not refused") }
    } catch {
      Issue.record("Unexpected \(error)")
    }
  }

  @Test func refusesExtensionsAndBuffers() {
    for bytes: [UInt8] in [[0x80, 2, 0x82, 1, 0x2E], [0x80, 2, 0x83, 1, 0, 0x2E], [0x80, 5, 0x97, 0x2E], [0x80, 4, 0x51, 0x2E]] {
      #expect(throws: PickleError.self) { try PickleReader.read(Data(bytes)) }
    }
  }

  @Test(arguments: [
    // Cut short, no STOP, nothing to stop with, a length beyond the end, a memo that was never written, appending to a
    // number, an unknown protocol, a dictionary with an odd number of items.
    [0x80, 0x02, 0x4E], [0x80, 0x02, 0x2E], [0x80, 0x02, 0x58, 0xFF, 0xFF, 0x00, 0x00, 0x61, 0x2E], [0x80, 0x02, 0x68, 0x07, 0x2E],
    [0x80, 0x02, 0x4B, 0x01, 0x4B, 0x02, 0x61, 0x2E], [0x80, 0x09, 0x4E, 0x2E], [0x28, 0x4B, 0x01, 0x64, 0x2E], [0x80, 0x02, 0x62, 0x2E],
    [0x53, 0x27, 0x61, 0x0A, 0x2E], [0x49, 0x39, 0x39, 0x39, 0x39, 0x39, 0x39, 0x39, 0x39, 0x39, 0x39, 0x39, 0x39, 0x39, 0x39, 0x39, 0x39, 0x39, 0x39, 0x39, 0x39, 0x0A, 0x2E],
  ] as [[UInt8]])
  func damaged(_ bytes: [UInt8]) {
    #expect(throws: PickleError.self) { try PickleReader.read(Data(bytes)) }
  }

  /// Small files that would become huge or never end if shared values were copied every time, or that nest without end.
  @Test func bombs() {
    // A list of the list before it, twice, forty times over: two to the power of forty values.
    var shared: [UInt8] = [0x80, 0x02, 0x5D, 0x71, 0x00]
    for level in 1...40 { shared += [0x5D, 0x71, UInt8(level), 0x28, 0x68, UInt8(level - 1), 0x68, UInt8(level - 1), 0x65] }
    shared.append(0x2E)
    #expect(throws: PickleError.tooLarge) { try PickleReader.read(Data(shared)) }
    // A list in itself.
    #expect(throws: PickleError.damaged) { try PickleReader.read(Data([0x80, 0x02, 0x5D, 0x71, 0x00, 0x68, 0x00, 0x61, 0x2E])) }
    // Lists in lists, deeper than anything real.
    var deep: [UInt8] = [0x80, 0x02]
    for _ in 0..<200 { deep.append(0x5D) }
    for _ in 0..<199 { deep.append(0x61) }
    deep.append(0x2E)
    #expect(throws: PickleError.damaged) { try PickleReader.read(Data(deep)) }
    // A memo far beyond anything written, and marks without end.
    #expect(throws: PickleError.tooLarge) { try PickleReader.read(Data([0x80, 0x02, 0x4E, 0x72, 0xFF, 0xFF, 0xFF, 0x7F, 0x2E])) }
    #expect(throws: PickleError.tooLarge) { try PickleReader.read(Data([0x80, 0x02] + Array(repeating: 0x28, count: 200_000) + [0x2E])) }
    // A line that never ends.
    #expect(throws: PickleError.tooLarge) { try PickleReader.read(Data([0x49] + Array(repeating: 0x31, count: (1 << 20) + 10))) }
  }

  /// Bytes from anywhere never crash it.
  @Test func randomBytes() {
    var generator = SystemRandomNumberGenerator()
    let valid = Py.object(Self.manager, [("torrents", .list([Self.torrentState(id: String(repeating: "ab", count: 20), savePath: "/x")]))]).protocol2
    for round in 0..<2_000 {
      var bytes = [UInt8](valid)
      for _ in 0..<(1 + round % 5) { bytes[Int.random(in: 0..<bytes.count, using: &generator)] = UInt8.random(in: 0...255, using: &generator) }
      if round.isMultiple(of: 3) { bytes = Array(bytes.prefix(Int.random(in: 0..<bytes.count, using: &generator))) }
      _ = try? PickleReader.read(Data(bytes))
    }
  }
}
