import Foundation
import Synchronization
import Testing
@testable import RemoteKit

/// A fragmented MP4 as FFmpeg writes it with `frag_keyframe+empty_moov+default_base_moof`, made by hand: one picture track
/// with 1,000 steps a second, and pieces of two samples of a second each, every one starting with a picture of its own.
enum Film {
  static func u32(_ value: UInt32) -> [UInt8] { [UInt8(value >> 24), UInt8(value >> 16 & 0xFF), UInt8(value >> 8 & 0xFF), UInt8(value & 0xFF)] }
  static func u64(_ value: UInt64) -> [UInt8] { u32(UInt32(value >> 32)) + u32(UInt32(value & 0xFFFF_FFFF)) }
  static func box(_ type: String, _ payload: [UInt8]) -> [UInt8] { u32(UInt32(payload.count + 8)) + Array(type.utf8) + payload }

  static var beginning: [UInt8] {
    let header = box("tkhd", [0, 0, 0, 3] + u32(0) + u32(0) + u32(1) + [UInt8](repeating: 0, count: 64))
    let times = box("mdhd", [0, 0, 0, 0] + u32(0) + u32(0) + u32(1_000) + u32(0) + u32(0))
    let handler = box("hdlr", [0, 0, 0, 0] + u32(0) + Array("vide".utf8) + [UInt8](repeating: 0, count: 13))
    let track = box("trak", header + box("mdia", times + handler))
    let extra = box("mvex", box("trex", [0, 0, 0, 0] + u32(1) + u32(1) + u32(0) + u32(0) + u32(0x1_0000)))
    return box("ftyp", Array("isom".utf8) + u32(512)) + box("moov", box("mvhd", [UInt8](repeating: 0, count: 100)) + track + extra)
  }

  /// One piece: a `moof` with its samples' times, and the `mdat` with as many bytes as `number` says.
  static func piece(_ number: UInt32, samples: UInt32 = 2, each: UInt32 = 1_000, isKeyframe: Bool = true) -> [UInt8] {
    let header = box("tfhd", [0, 0x02, 0x00, 0x08] + u32(1) + u32(each))
    let start = box("tfdt", [1, 0, 0, 0] + u64(UInt64(number) * UInt64(samples * each)))
    let run = box("trun", [0, 0, 0, 0x05] + u32(samples) + u32(0) + u32(isKeyframe ? 0x0200_0000 : 0x0101_0000))
    let moof = box("moof", box("mfhd", [0, 0, 0, 0] + u32(number)) + box("traf", header + start + run))
    return moof + box("mdat", [UInt8](repeating: UInt8(truncatingIfNeeded: number), count: 100 + Int(number)))
  }

  /// Ten seconds: five pieces of two.
  static var whole: [UInt8] { beginning + (0..<5).flatMap { piece($0) } }
}

/// A converter that writes `Film.whole` in small pieces, and counts what's asked of it.
final class FakeConverter: RemoteConverter {
  let offered: [String]
  let refusal: RemoteFailure?
  private let log = Mutex<[(address: String, profile: String, start: Double)]>([])
  private let made = Mutex<[FakeRun]>([])

  init(offered: [String] = ["1080p", "720p", "480p", "audio"], refusal: RemoteFailure? = nil) {
    self.offered = offered
    self.refusal = refusal
  }

  var started: [(address: String, profile: String, start: Double)] { log.withLock { $0 } }
  var runs: [FakeRun] { made.withLock { $0 } }

  func profiles() async -> [String] { offered }

  func start(_ address: String, profile: String, from start: Double) async throws -> any RemoteConverterRun {
    if let refusal { throw refusal }
    log.withLock { $0.append((address, profile, start)) }
    let run = FakeRun(Film.whole)
    made.withLock { $0.append(run) }
    return run
  }
}

final class FakeRun: RemoteConverterRun {
  private let pieces: Mutex<[Data]>
  private let stopped = Mutex(0)

  init(_ bytes: [UInt8]) {
    pieces = Mutex(stride(from: 0, to: bytes.count, by: 97).map { Data(bytes[$0..<min($0 + 97, bytes.count)]) })
  }

  var stops: Int { stopped.withLock { $0 } }

  func read() async -> Data? { pieces.withLock { $0.isEmpty ? nil : $0.removeFirst() } }
  func length() async -> Double? { 10 }
  func stop() async { stopped.withLock { $0 += 1 } }
}

@Suite("Converting while it plays", .timeLimit(.minutes(1)))
struct ConvertingTests {
  let me = RemoteDevice(name: "iPhone", system: "iOS", app: "Swirl", key: Data(repeating: 1, count: 32), rights: .control, paired: Date(), lastUsed: Date())
  let other = RemoteDevice(name: "Pixel", system: "Android", app: "Swirl", key: Data(repeating: 2, count: 32), rights: .control, paired: Date(), lastUsed: Date())

  private func call(_ engine: RemoteEngine, _ method: String, _ arguments: JSONValue, as device: RemoteDevice? = nil) async throws -> JSONValue {
    try await engine.handle(RemoteCall(method: method, arguments: arguments, device: device ?? me))
  }

  private func failure(_ engine: RemoteEngine, _ method: String, _ arguments: JSONValue, as device: RemoteDevice? = nil) async -> RemoteFailure? {
    do {
      _ = try await call(engine, method, arguments, as: device)
      return nil
    } catch {
      return RemoteFailure(error)
    }
  }

  private func read(_ engine: RemoteEngine, _ id: String, _ part: String?, as device: RemoteDevice? = nil) async throws -> Data {
    var arguments: [String: JSONValue] = ["id": .string(id), "offset": 0, "length": .integer(1 << 20)]
    if let part { arguments["part"] = .string(part) }
    let chunk = try await call(engine, "stream.read", .object(arguments), as: device)
    return try #require(chunk["data"]?.bytesValue)
  }

  @Test func readsWhatADeviceAsksFor() throws {
    #expect(try RemoteConversionRequest(["id": "a"]) == nil)
    #expect(try RemoteConversionRequest(["convert": .null]) == nil)
    #expect(try RemoteConversionRequest(["convert": "720p"]) == RemoteConversionRequest(profile: "720p", start: 0))
    #expect(try RemoteConversionRequest(["convert": "720p", "start": 61.5])?.start == 61.5)
    // Before the beginning is the beginning, and after two days is two days.
    #expect(try RemoteConversionRequest(["convert": "720p", "start": -20])?.start == 0)
    #expect(try RemoteConversionRequest(["convert": "720p", "start": 1e12])?.start == 172_800)
    for wrong: JSONValue in [["convert": 720], ["convert": ""], ["convert": "../../etc"], ["convert": "a b"], ["convert": .string(String(repeating: "x", count: 17))]] {
      #expect(throws: RemoteError.self) { try RemoteConversionRequest(wrong) }
    }
    #expect(throws: RemoteError.self) { try RemoteConversionRequest(["convert": "720p", "start": "soon"]) }
    #expect(RemoteConversionRequest.engineArguments(["id": "a", "convert": "720p", "start": 3]) == ["id": "a", "forConverting": true])
    #expect(RemoteConversionRequest(profile: "audio", start: 12).arguments == ["convert": "audio", "start": 12])
  }

  @Test func readsOnlyNamesAmongTheOffers() {
    #expect(RemoteConversionRequest.profiles(in: ["profiles": ["720p", "720p", "audio", 3, "no way", "../x"]]) == ["720p", "audio"])
    #expect(RemoteConversionRequest.profiles(in: ["profiles": "720p"]).isEmpty)
    #expect(RemoteConversionRequest.profiles(in: .null).isEmpty)
    let many = JSONValue.object(["profiles": .array((0..<100).map { .string("p\($0)") })])
    #expect(RemoteConversionRequest.profiles(in: many).count == 16)
  }

  @Test func convertingNeedsWhatPlayingNeeds() throws {
    let offers = try #require(RemoteMethods.all[RemoteConversionRequest.offers])
    #expect(offers.right == .control)
    for method in ["torrent.streamURL", "media.playURL", "cloud.playURL"] {
      let rule = try #require(RemoteMethods.all[method])
      #expect(rule.needs(["id": "a", "convert": "720p", "start": 30]) == .control)
    }
  }

  @Test func saysWhatItConvertsTo() async throws {
    let engine = RemoteEngine(dispatcher: Dispatch().dispatcher, converter: FakeConverter(offered: ["720p", "audio"]))
    #expect(try await call(engine, "stream.conversions", [:]) == ["profiles": ["720p", "audio"]])
    let without = RemoteEngine(dispatcher: Dispatch().dispatcher)
    #expect(try await call(without, "stream.conversions", [:]) == ["profiles": []])
  }

  @Test func convertsATorrentsFileIntoAPlaylistThatGrows() async throws {
    let dispatch = Dispatch(), converter = FakeConverter()
    let engine = RemoteEngine(dispatcher: dispatch.dispatcher, converter: converter)
    let answer = try await call(engine, "torrent.streamURL", ["id": "abc", "index": 0, "convert": "720p", "start": 30])
    let link = try #require(answer["url"]?.stringValue)
    let id = try #require(RemoteStream.id(in: link))
    #expect(link.hasSuffix("/index.m3u8"))
    #expect(answer["type"] == "application/vnd.apple.mpegurl")
    #expect(answer["conversion"] == ["profile": "720p", "start": 30, "length": 10])
    // The engine knows nothing of converting but that it has to serve the file, and the converter reads its own address.
    #expect(dispatch.arguments("torrent.streamURL") == [["id": "abc", "index": 0, "forConverting": true]])
    #expect(converter.started.map { $0.address } == ["http://127.0.0.1:5000/token/abc/0/Film%20One.mkv"])
    #expect(converter.started.map { $0.start } == [30])

    #expect(try await read(engine, id, "init.mp4") == Data(Film.beginning))
    #expect(try await read(engine, id, "0.m4s") == Data(Film.piece(0) + Film.piece(1)))
    // The last part waits until it's made.
    #expect(try await read(engine, id, "2.m4s") == Data(Film.piece(4)))
    let playlist = String(decoding: try await read(engine, id, nil), as: UTF8.self)
    #expect(playlist.hasPrefix("#EXTM3U\n"))
    #expect(playlist.contains("#EXT-X-PLAYLIST-TYPE:EVENT\n"))
    #expect(playlist.contains("#EXT-X-MAP:URI=\"init.mp4\"\n"))
    #expect(playlist.contains("#EXTINF:4.00000,\n0.m4s\n#EXTINF:4.00000,\n1.m4s\n#EXTINF:2.00000,\n2.m4s\n#EXT-X-ENDLIST\n"))

    // Only the device it's for reads it, and only names of its own.
    #expect(await failure(engine, "stream.read", ["id": .string(id), "offset": 0], as: other)?.code == "notFound")
    #expect(await failure(engine, "stream.read", ["id": .string(id), "offset": 0, "part": "../0.m4s"])?.detail == "part")
    #expect(await failure(engine, "stream.read", ["id": .string(id), "offset": 0, "part": "9.m4s"])?.code == "notFound")

    _ = try await call(engine, "stream.close", ["id": .string(id)])
    #expect(converter.runs.first.map { $0.stops >= 1 } == true)
    #expect(await engine.conversions.count == 0)
    #expect(await failure(engine, "stream.read", ["id": .string(id), "offset": 0])?.code == "notFound")
  }

  @Test func startsAgainWhereTheDeviceSeeks() async throws {
    let converter = FakeConverter()
    let engine = RemoteEngine(dispatcher: Dispatch().dispatcher, converter: converter)
    _ = try await call(engine, "torrent.streamURL", ["id": "abc", "index": 0, "convert": "480p"])
    _ = try await call(engine, "torrent.streamURL", ["id": "abc", "index": 0, "convert": "480p", "start": 600])
    // The first one of the same file ended before the second began, so that it doesn't take a place of its own.
    #expect(converter.runs.count == 2)
    #expect(converter.runs.first.map { $0.stops >= 1 } == true)
    #expect(converter.started.map { $0.start } == [0, 600])
    #expect(await engine.conversions.count == 1)
  }

  @Test func refusesWhatItCantConvert() async throws {
    let converter = FakeConverter(offered: ["720p"])
    let engine = RemoteEngine(dispatcher: Dispatch().dispatcher, converter: converter)
    let unknown = await failure(engine, "torrent.streamURL", ["id": "abc", "index": 0, "convert": "4k"])
    #expect(unknown?.code == "invalid")
    #expect(unknown?.detail == "convert")
    // A video that still plays from its website isn't anything the converter may read. A finished file comes at an address of
    // the engine's (ConvertingFilesTests.swift).
    #expect(await failure(engine, "media.playURL", ["id": "site", "convert": "720p"])?.code == "cantConvert")
    #expect(converter.started.isEmpty)

    let without = RemoteEngine(dispatcher: Dispatch().dispatcher)
    #expect(await failure(without, "torrent.streamURL", ["id": "abc", "index": 0, "convert": "720p"])?.code == "cantConvert")
    let none = RemoteEngine(dispatcher: Dispatch().dispatcher, converter: FakeConverter(offered: []))
    #expect(await failure(none, "torrent.streamURL", ["id": "abc", "index": 0, "convert": "720p"])?.code == "cantConvert")
    let full = RemoteEngine(dispatcher: Dispatch().dispatcher, converter: FakeConverter(refusal: RemoteConversionRequest.busy))
    #expect(await failure(full, "torrent.streamURL", ["id": "abc", "index": 0, "convert": "720p"])?.code == "busy")
    // Without `convert`, it plays as it is.
    let plain = try await call(engine, "torrent.streamURL", ["id": "abc", "index": 0])
    #expect(plain["conversion"] == nil)
  }

  @Test func letsGoOfTheCloudsFileOnceItEnds() async throws {
    let dispatch = Dispatch()
    let engine = RemoteEngine(dispatcher: dispatch.dispatcher, converter: FakeConverter())
    let answer = try await call(engine, "cloud.playURL", ["id": "x", "path": "/Films/Film.mkv", "convert": "720p"])
    let id = try #require(answer["url"]?.stringValue.flatMap(RemoteStream.id(in:)))
    _ = try await call(engine, "cloud.stopPlaying", ["url": .string("swirl-stream://\(id)/index.m3u8")])
    #expect(dispatch.arguments("cloud.stopPlaying") == [["url": "http://127.0.0.1:6000/key/index.m3u8"]])
  }
}

@Suite("Converted parts' hostile input")
struct ConvertedPartsTests {
  private func parts(_ bytes: [UInt8], by size: Int = 41, limits: ConvertedParts.Limits = ConvertedParts.Limits()) throws -> ([ConvertedParts.Part], ConvertedParts) {
    var cutter = ConvertedParts(limits: limits)
    var found: [ConvertedParts.Part] = []
    for start in stride(from: 0, to: bytes.count, by: size) { found += try cutter.add(Data(bytes[start..<min(start + size, bytes.count)])) }
    if let last = cutter.finish() { found.append(last) }
    return (found, cutter)
  }

  @Test func cutsPiecesIntoPartsOfAFewSeconds() throws {
    let (found, cutter) = try parts(Film.whole)
    #expect(cutter.beginning == Data(Film.beginning))
    #expect(found.map(\.length) == [4, 4, 2])
    #expect(found.first?.data == Data(Film.piece(0) + Film.piece(1)))
  }

  @Test func cutsOnlyWherePicturesStartOnTheirOwn() throws {
    let bytes = Film.beginning + Film.piece(0) + Film.piece(1) + Film.piece(2, isKeyframe: false) + Film.piece(3) + Film.piece(4)
    #expect(try parts(bytes).0.map(\.length) == [6, 4])
    // Without such pictures, a part ends all the same once it's long enough.
    let still = Film.beginning + (0..<8).flatMap { Film.piece($0, isKeyframe: $0 == 0) }
    #expect(try parts(still).0.map(\.length) == [8, 8])
  }

  @Test func waitsForWhatIsntComplete() throws {
    var cutter = ConvertedParts()
    let bytes = Film.whole
    let first = try cutter.add(Data(bytes[..<(Film.beginning.count - 1)]))
    #expect(first.isEmpty)
    #expect(cutter.beginning == nil)
    let rest = try cutter.add(Data(bytes[(Film.beginning.count - 1)...]))
    #expect(rest.count == 2)
  }

  private func problem(_ bytes: [UInt8], limits: ConvertedParts.Limits = ConvertedParts.Limits()) -> ConvertedParts.Problem? {
    var cutter = ConvertedParts(limits: limits)
    do throws(ConvertedParts.Problem) {
      _ = try cutter.add(Data(bytes))
      return nil
    } catch {
      return error
    }
  }

  @Test func refusesBoxesItCantRead() {
    // A size of 0 would go on to the end, which a stream doesn't have, and one smaller than its header is none.
    #expect(problem(Film.u32(0) + Array("ftyp".utf8)) == .unreadable)
    #expect(problem(Film.u32(5) + Array("ftyp".utf8)) == .unreadable)
    #expect(problem(Film.u32(1) + Array("mdat".utf8) + Film.u64(1 << 40)) == .tooLarge)
    #expect(problem(Film.u32(2_000) + Array("mdat".utf8), limits: ConvertedParts.Limits(largestBox: 1 << 10)) == .tooLarge)
    // Pieces before anything says what's in them, and a beginning without tracks.
    #expect(problem(Film.piece(0)) == .unreadable)
    #expect(problem(Film.box("moov", Film.box("mvhd", [0, 0, 0, 0]))) == .unreadable)
    #expect(problem(Film.whole) == nil)
  }

  @Test func believesNoCountsThatDontFit() throws {
    // A run that claims four billion samples has room for none in its box.
    let header = Film.box("tfhd", [0, 0x02, 0x00, 0x08] + Film.u32(1) + Film.u32(1_000))
    let run = Film.box("trun", [0, 0, 0x01, 0x00] + Film.u32(.max))
    let bytes = Film.beginning + Film.box("moof", Film.box("traf", header + run)) + Film.box("mdat", [1, 2, 3]) + Film.piece(1)
    let found = try parts(bytes).0
    #expect(found.count == 1)
    #expect(found.allSatisfy { $0.length >= 0.1 && $0.length < 10 })
  }

  @Test func neverTrapsOnNoise() {
    // The same noise every time, so that a failure can be found again.
    var state: UInt64 = 0x9E37_79B9_7F4A_7C15
    for round in 0..<200 {
      var bytes = round % 2 == 0 ? Film.whole : []
      for _ in 0..<(round * 7 % 400) {
        state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        bytes.append(UInt8(truncatingIfNeeded: state >> 33))
      }
      if round % 3 == 0, bytes.count > 20 { bytes[Int(state % UInt64(bytes.count))] ^= 0xFF }
      var cutter = ConvertedParts(limits: ConvertedParts.Limits(largestBox: 1 << 16))
      _ = try? cutter.add(Data(bytes))
      _ = cutter.finish()
    }
  }

  @Test func readsOnlyItsOwnPartNames() {
    #expect(RemoteConversion.index(of: "12.m4s") == 12)
    #expect(RemoteConversion.index(of: "0.m4s") == 0)
    for wrong in ["x.m4s", ".m4s", "1234567.m4s", "-1.m4s", "1.mp4", "../1.m4s", "１.m4s"] { #expect(RemoteConversion.index(of: wrong) == nil) }
    let piece = RemoteConversion.slice(Data("0123456789".utf8), 8, 100, type: "video/mp4")
    #expect(piece.data == Data("89".utf8))
    #expect(piece.size == 10)
    #expect(RemoteConversion.slice(Data("0123".utf8), 99, 10, type: "video/mp4").data.isEmpty)
  }
}
