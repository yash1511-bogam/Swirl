import Foundation
import Testing

@testable import DownloadKit

/// A new address for a download's file (`DownloadEngine.replaceLink`): it's only used where it shows that it has the same
/// file, and then the download goes on where it stopped. A link found on its page goes on after a pause too.
@Suite("Replacing a link", .serialized, .timeLimit(.minutes(5)))
struct LinkReplacementTests {
  // MARK: What's decided

  private static let tag = DownloadValidator(etag: "\"v1\"")

  private static func facts(
    known: Int64? = 4 << 20, previous: DownloadValidator? = tag, digests: [DownloadDigest] = [], strong: Bool = false, bytes: Bool = true, reads: Bool = true
  ) -> LinkComparison.Facts {
    LinkComparison.Facts(known: known, previous: previous, digests: digests, hasStrongCheck: strong, hasBytes: bytes, readsBytes: reads)
  }

  @Test func anotherSizeIsAnotherFile() throws {
    let answer = LinkComparison.Answer(size: 3 << 20, validator: Self.tag, sentParts: true, parts: [Data([1])])
    #expect(throws: DownloadLinkRefusal.otherSize(new: 3 << 20, old: 4 << 20)) { try LinkComparison.decide(Self.facts(), answer, here: [Data([1])]) }
    // Also where nothing is here yet.
    #expect(throws: DownloadLinkRefusal.otherSize(new: 3 << 20, old: 4 << 20)) {
      try LinkComparison.decide(Self.facts(bytes: false, reads: false), LinkComparison.Answer(size: 3 << 20), here: [])
    }
  }

  @Test func bytesThatDifferAreAnotherFileWhateverTheServerClaims() throws {
    let answer = LinkComparison.Answer(size: 4 << 20, validator: Self.tag, sentParts: true, parts: [Data([1, 2]), Data([3])])
    #expect(throws: DownloadLinkRefusal.otherFile) { try LinkComparison.decide(Self.facts(), answer, here: [Data([1, 2]), Data([4])]) }
    #expect(try LinkComparison.decide(Self.facts(), answer, here: [Data([1, 2]), Data([3])]).validator == Self.tag)
    // Another validator doesn't matter where the bytes are the same.
    let moved = LinkComparison.Answer(size: 4 << 20, validator: DownloadValidator(etag: "\"cdn\""), sentParts: true, parts: [Data([1, 2]), Data([3])])
    #expect(try LinkComparison.decide(Self.facts(), moved, here: [Data([1, 2]), Data([3])]).validator == DownloadValidator(etag: "\"cdn\""))
  }

  @Test func aChecksumOfAnotherFileIsRefused() throws {
    let mine = try #require(DownloadDigest(text: String(repeating: "ab", count: 32)))
    let theirs = try #require(DownloadDigest(text: String(repeating: "cd", count: 32), from: .server))
    let answer = LinkComparison.Answer(size: 4 << 20, validator: Self.tag, digests: [theirs], sentParts: true, parts: [Data([1])])
    #expect(throws: DownloadLinkRefusal.otherFile) { try LinkComparison.decide(Self.facts(digests: [mine], strong: true), answer, here: [Data([1])]) }
  }

  @Test func whatsInTheCloudNeedsTheServersWord() throws {
    // A stream's bytes can't be read back, so only a validator or a checksum its server sends shows the same file.
    let stream = Self.facts(reads: false)
    #expect(try LinkComparison.decide(stream, LinkComparison.Answer(size: 4 << 20, validator: Self.tag, sentParts: true), here: []).validator == Self.tag)
    let other = LinkComparison.Answer(size: 4 << 20, validator: DownloadValidator(etag: "\"v2\""), sentParts: true)
    #expect(throws: DownloadLinkRefusal.cannotTell) { try LinkComparison.decide(stream, other, here: []) }
    let digest = try #require(DownloadDigest(text: String(repeating: "ab", count: 32)))
    let checksummed = LinkComparison.Answer(size: 4 << 20, digests: [digest], sentParts: true)
    let proof = try LinkComparison.decide(Self.facts(digests: [digest], strong: true, reads: false), checksummed, here: [])
    #expect(proof.digests == [digest])
    // Nor without a size.
    #expect(throws: DownloadLinkRefusal.cannotTell) { try LinkComparison.decide(stream, LinkComparison.Answer(validator: Self.tag, sentParts: true), here: []) }
  }

  @Test func nothingHereTakesAnyFileOfTheSize() throws {
    let proof = try LinkComparison.decide(Self.facts(previous: nil, bytes: false, reads: false), LinkComparison.Answer(size: 4 << 20), here: [])
    #expect(proof.validator == nil)
    #expect(try LinkComparison.decide(Self.facts(known: nil, previous: nil, bytes: false, reads: false), LinkComparison.Answer(), here: []).digests.isEmpty)
  }

  @Test func aServerThatProvesNothingCantGoOn() throws {
    // The same bytes, but nothing that shows from one request to the next that its file stays the same.
    let answer = LinkComparison.Answer(size: 4 << 20, sentParts: true, parts: [Data([1])])
    #expect(throws: DownloadLinkRefusal.cannotContinue) { try LinkComparison.decide(Self.facts(), answer, here: [Data([1])]) }
    // A checksum shows it at the end.
    #expect(try LinkComparison.decide(Self.facts(strong: true), answer, here: [Data([1])]).validator == nil)
  }

  @Test func aServerThatOnlySendsWholeFilesNeedsTheSameValidator() throws {
    #expect(try LinkComparison.decide(Self.facts(), LinkComparison.Answer(size: 4 << 20, validator: Self.tag), here: []).validator == Self.tag)
    let other = LinkComparison.Answer(size: 4 << 20, validator: DownloadValidator(etag: "\"v2\""))
    #expect(throws: DownloadLinkRefusal.cannotTell) { try LinkComparison.decide(Self.facts(), other, here: []) }
    // A matching checksum shows the same file, but such a server would send it all again.
    let digest = try #require(DownloadDigest(text: String(repeating: "ab", count: 32)))
    let whole = LinkComparison.Answer(size: 4 << 20, validator: DownloadValidator(etag: "\"v2\""), digests: [digest])
    #expect(throws: DownloadLinkRefusal.cannotContinue) { try LinkComparison.decide(Self.facts(digests: [digest], strong: true), whole, here: []) }
  }

  @Test func theStartAndTheEndOfWhatsHereAreCompared() {
    #expect(LinkComparison.samples(of: ByteRanges(), length: 64).isEmpty)
    #expect(LinkComparison.samples(of: ByteRanges([0..<40]), length: 64) == [0..<40])
    #expect(LinkComparison.samples(of: ByteRanges([0..<1_000]), length: 64) == [0..<64, 936..<1_000])
    #expect(LinkComparison.samples(of: ByteRanges([100..<130, 500..<2_000]), length: 64) == [100..<130, 1_936..<2_000])
    #expect(LinkComparison.samples(of: ByteRanges([0..<1_000]), length: 0).isEmpty)
  }

  // MARK: With servers

  @Test func aNewLinkToTheSameFileGoesOnWhereItStopped() async throws {
    let rig = try await ReplacementRig()
    defer { rig.close() }
    let size: Int64 = 8 << 20
    rig.routeExpiring(size: size)
    // Another server has the same file, with a validator of its own.
    rig.server.route("cdn.example") { request in
      guard request.path == "/file.bin?token=2" else { return TestServer.Response(status: 404) }
      return TestServer.file(request, size: size, etag: "\"cdn\"")
    }
    let request = try rig.request("http://files.example/file.bin?token=1")
    let failed = try await rig.download(request)
    #expect(failed.state == .failed)
    let have = failed.received
    #expect(have > 0 && have < size)
    let replaced = try await rig.engine.replaceLink(try #require(URL(string: "http://cdn.example/file.bin?token=2")), of: request.id)
    #expect(replaced.state == .paused)
    #expect(replaced.url.absoluteString == "http://cdn.example/file.bin?token=2")
    #expect(replaced.received == have)
    #expect(replaced.error == nil)
    await rig.engine.resume(request.id)
    let status = try await rig.engine.finished(request.id)
    #expect(status.state == .done)
    #expect(!status.warnings.contains(.startedOver) && !status.warnings.contains(.cannotContinue))
    #expect(try rig.content(of: status) == TestServer.content(Int(size)))
    // Apart from the two small stretches that were compared, nothing that was here came again.
    let asked = rig.server.requests(to: "cdn.example").compactMap(\.range)
    #expect(asked.contains { $0.first >= have })
    #expect(asked.allSatisfy { $0.first >= have || ($0.last ?? .max) - $0.first < FileDownload.comparedBytes })
  }

  @Test func aNewLinkToAnotherFileIsRefusedAndNothingChanges() async throws {
    let rig = try await ReplacementRig()
    defer { rig.close() }
    let size: Int64 = 4 << 20
    rig.routeExpiring(size: size)
    let other: @Sendable (Int64) -> UInt8 = { TestServer.byte($0) &+ 1 }
    rig.server.route("cdn.example") { request in
      switch request.path {
      case "/same-size.bin": return TestServer.file(request, size: size, etag: "\"v2\"", byte: other)
      case "/smaller.bin": return TestServer.file(request, size: size / 2)
      case "/wrong-parts.bin":
        // It says it sends what was asked for, and sends another stretch.
        var response = TestServer.file(request, size: size, etag: "\"v3\"")
        response.body = .generated(0..<Int64(64 << 10), TestServer.byte)
        response.headers["Content-Range"] = "bytes 1-65536/\(size)"
        return response
      default: return TestServer.Response(status: 404)
      }
    }
    let request = try rig.request("http://files.example/file.bin?token=1")
    let failed = try await rig.download(request)
    #expect(failed.state == .failed)
    let sameSize = try #require(URL(string: "http://cdn.example/same-size.bin"))
    let smaller = try #require(URL(string: "http://cdn.example/smaller.bin"))
    let wrongParts = try #require(URL(string: "http://cdn.example/wrong-parts.bin"))
    let gone = try #require(URL(string: "http://cdn.example/gone.bin"))
    let gopher = try #require(URL(string: "gopher://cdn.example/file.bin"))
    await #expect(throws: DownloadLinkRefusal.otherFile) { try await rig.engine.replaceLink(sameSize, of: request.id) }
    await #expect(throws: DownloadLinkRefusal.otherSize(new: size / 2, old: size)) { try await rig.engine.replaceLink(smaller, of: request.id) }
    await #expect(throws: DownloadLinkRefusal.cannotTell) { try await rig.engine.replaceLink(wrongParts, of: request.id) }
    await #expect(throws: DownloadError.notFound) { try await rig.engine.replaceLink(gone, of: request.id) }
    await #expect(throws: DownloadLinkRefusal.sameLink) { try await rig.engine.replaceLink(failed.url, of: request.id) }
    await #expect(throws: DownloadError.unsupported(scheme: "gopher")) { try await rig.engine.replaceLink(gopher, of: request.id) }
    let after = try #require(await rig.engine.status(of: request.id))
    #expect(after.state == .failed)
    #expect(after.url == failed.url)
    #expect(after.received == failed.received)
  }

  @Test func aNewLinkNearbyOnlyWhereThePersonTypedIt() async throws {
    let rig = try await ReplacementRig(names: ["nas.example": ["192.168.1.20"]])
    defer { rig.close() }
    let size: Int64 = 4 << 20
    rig.routeExpiring(size: size)
    rig.server.route("nas.example") { request in
      guard request.path == "/file.bin" else { return TestServer.Response(status: 404) }
      return TestServer.file(request, size: size)
    }
    let request = try rig.request("http://files.example/file.bin?token=1")
    _ = try await rig.download(request)
    let nearby = try #require(URL(string: "http://nas.example/file.bin"))
    await #expect(throws: DownloadError.localAddress(host: "nas.example")) { try await rig.engine.replaceLink(nearby, of: request.id) }
    #expect(rig.server.requests(to: "nas.example").isEmpty)
    let replaced = try await rig.engine.replaceLink(nearby, of: request.id, typedByPerson: true)
    #expect(replaced.url == nearby)
    await rig.engine.resume(request.id)
    let status = try await rig.engine.finished(request.id)
    #expect(status.state == .done)
    #expect(try rig.content(of: status) == TestServer.content(Int(size)))
  }

  @Test func aLinkFoundOnItsPageStillGoesOnAfterAPause() async throws {
    let rig = try await ReplacementRig { configuration in
      configuration.renewLink = { _, old in old.absoluteString.hasSuffix("?token=1") ? URL(string: "http://files.example/file.bin?token=2") : nil }
    }
    defer { rig.close() }
    let size: Int64 = 24 << 20
    let served = Count()
    rig.server.route("files.example") { request in
      switch request.path {
      case "/file.bin?token=1":
        guard served.next() == 1 else { return TestServer.Response(status: 403) }
        var response = TestServer.file(request, size: size)
        response.cutAfter = 1 << 20
        return response
      case "/file.bin?token=2":
        var response = TestServer.file(request, size: size)
        response.delay = .milliseconds(20)
        return response
      default:
        return TestServer.Response(status: 404)
      }
    }
    let request = try rig.request("http://files.example/file.bin?token=1", connections: nil)
    try await rig.engine.add(request)
    try await rig.engine.waitFor(request.id) { $0.url.absoluteString.hasSuffix("?token=2") && $0.received >= 2 << 20 }
    await rig.engine.pause(request.id)
    try await rig.engine.waitFor(request.id) { $0.state == .paused }
    await rig.engine.resume(request.id)
    let status = try await rig.engine.finished(request.id)
    #expect(status.state == .done)
    // What proved the file went with the new address, so the run after the pause went on with it.
    #expect(!status.warnings.contains(.cannotContinue) && !status.warnings.contains(.startedOver))
    #expect(try rig.content(of: status) == TestServer.content(Int(size)))
  }
}

/// A server, a folder and an engine for one test, with a link that expires.
private struct ReplacementRig {
  let server: TestServer
  let scratch: Scratch
  let engine: DownloadEngine

  init(names: [String: [String]] = [:], _ configure: (inout DownloadEngine.Configuration) -> Void = { _ in }) async throws {
    server = try await TestServer.start()
    scratch = try Scratch()
    var configuration = DownloadEngine.Configuration(folder: scratch.state)
    configuration.network = server.network(names: names)
    configuration.timing = .quick
    configure(&configuration)
    engine = DownloadEngine(configuration: configuration)
  }

  /// A download into the test's folder over one connection, so that the link's one good answer is the one that has bytes.
  func request(_ link: String, connections: Int? = 1) throws -> DownloadRequest {
    DownloadRequest(url: try #require(URL(string: link)), destination: .folder(scratch.downloads), connections: connections, looksForChecksumFile: false)
  }

  /// Adds a download, and waits until it's done or failed.
  func download(_ request: DownloadRequest) async throws -> DownloadStatus {
    try await engine.add(request)
    return try await engine.finished(request.id)
  }

  func content(of status: DownloadStatus) throws -> Data { try Data(contentsOf: try #require(status.file)) }

  /// "files.example/file.bin?token=1" sends part of the file once, and has expired by the time the connection breaks.
  func routeExpiring(size: Int64) {
    let served = Count()
    server.route("files.example") { request in
      guard request.path == "/file.bin?token=1", served.next() == 1 else { return TestServer.Response(status: 403) }
      var response = TestServer.file(request, size: size)
      response.cutAfter = min(3 << 20, size / 2)
      return response
    }
  }

  func close() {
    server.stop()
    scratch.remove()
  }
}
