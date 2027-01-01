import Foundation
import Testing

@testable import DownloadKit

/// What's lent to the system's background downloads (iOS): only what's missing, in parts that ask for the same file, taken back
/// only when an answer is that part of that file from an address that may be visited, and given back otherwise, so that the
/// download's own connections load it. Nothing is loaded twice, and the file is right at the end.
@Suite("Lending to the system", .serialized)
struct HandOffTests {
  private static let size: Int64 = 48 << 20

  private struct Rig {
    let server: TestServer
    let scratch: Scratch
    let engine: DownloadEngine

    init() async throws {
      server = try await TestServer.start()
      scratch = try Scratch()
      var configuration = DownloadEngine.Configuration(folder: scratch.state)
      configuration.network = server.network(names: [:])
      configuration.timing = .quick
      engine = DownloadEngine(configuration: configuration)
      server.route("files.example") { request in
        guard request.path == "/disk.img" else { return TestServer.Response(status: 404) }
        return TestServer.file(request, size: HandOffTests.size)
      }
    }

    /// A download that's running, slowly enough by its own limit that most of it is still missing when it's lent.
    func started() async throws -> DownloadRequest {
      let request = DownloadRequest(
        url: try #require(URL(string: "http://files.example/disk.img")), destination: .folder(scratch.downloads), looksForChecksumFile: false,
        speedLimit: 2 << 20)
      try await engine.add(request)
      try await engine.waitFor(request.id) { $0.state == .downloading && $0.received >= 1 << 20 }
      return request
    }

    /// What the system would have loaded for a part: the bytes of `range`, in a file of their own.
    func loaded(_ range: Range<Int64>, shiftedBy shift: Int64 = 0) throws -> URL {
      let file = scratch.root.appending(path: "part-\(range.lowerBound)-\(UUID().uuidString)", directoryHint: .notDirectory)
      try Data(range.map { TestServer.byte($0 + shift) }).write(to: file)
      return file
    }

    func answer(_ range: Range<Int64>, etag: String = "\"v1\"") -> [String: String] {
      ["Content-Range": "bytes \(range.lowerBound)-\(range.upperBound - 1)/\(HandOffTests.size)", "ETag": etag, "Content-Length": "\(range.count)"]
    }

    func close() {
      server.stop()
      scratch.remove()
    }
  }

  @Test func whatsLentIsWhatsMissingAndComesBackJoined() async throws {
    let rig = try await Rig()
    defer { rig.close() }
    let request = try await rig.started()
    let before = rig.server.requests(to: "files.example").count
    let handOff = try #require(await rig.engine.handOff(request.id, partSize: 8 << 20))
    #expect(handOff.size == Self.size)
    #expect(handOff.parts.count >= 4)
    var lent = ByteRanges()
    for part in handOff.parts {
      #expect(part.headers["Range"] == "bytes=\(part.range.lowerBound)-\(part.range.upperBound - 1)")
      #expect(part.headers["If-Range"] == "\"v1\"")
      #expect(part.headers["Accept-Encoding"] == "identity")
      #expect(part.headers.keys.allSatisfy { !["authorization", "cookie"].contains($0.lowercased()) })
      #expect(part.range.count <= 8 << 20)
      // No part is lent twice.
      #expect(lent.gaps(in: part.range) == [part.range])
      lent.insert(part.range)
      #expect(part.url.host() == "files.example")
    }
    #expect(await rig.engine.lent(request.id).reduce(Int64(0)) { $0 + Int64($1.count) } == lent.count)
    // Lent again, nothing more is: it's all with the system already.
    #expect(await rig.engine.handOff(request.id) == nil)
    for part in handOff.parts {
      let file = try rig.loaded(part.range)
      let result = await rig.engine.takeBack(request.id, range: part.range, from: file, address: part.url, status: 206, headers: rig.answer(part.range))
      #expect(result == .joined)
    }
    let status = try await rig.engine.finished(request.id)
    #expect(status.state == .done)
    #expect(status.received == Self.size)
    #expect(try Data(contentsOf: try #require(status.file)) == TestServer.content(Int(Self.size)))
    #expect(await rig.engine.lent(request.id).isEmpty)
    // From then on, the download's own connections never asked for anything that was lent. One that had only just been opened
    // is cut off, and its part is lent. Only iOS is lent anything, and elsewhere a request that was just being made then may
    // still go out.
    #if canImport(Darwin)
    #expect(rig.server.requests(to: "files.example").dropFirst(before).compactMap(\.range).allSatisfy { !lent.contains($0.first) })
    #endif
  }

  @Test func anAnswerThatIsntThePartIsGivenBackAndLoadedHere() async throws {
    let rig = try await Rig()
    defer { rig.close() }
    let request = try await rig.started()
    let handOff = try #require(await rig.engine.handOff(request.id, partSize: 8 << 20))
    #expect(handOff.parts.count >= 4)
    let parts = handOff.parts
    // Another stretch of the file than the one that was asked for.
    let shifted = parts[0].range.lowerBound + 1..<parts[0].range.upperBound + 1
    #expect(
      await rig.engine.takeBack(request.id, range: parts[0].range, from: try rig.loaded(parts[0].range, shiftedBy: 1), address: parts[0].url, status: 206,
        headers: rig.answer(shifted)) == .refused(.wrongAnswer))
    // A whole answer to `If-Range`: the file changed on the server.
    #expect(
      await rig.engine.takeBack(request.id, range: parts[1].range, from: try rig.loaded(parts[1].range), address: parts[1].url, status: 200,
        headers: ["ETag": "\"v2\""]) == .refused(.changed))
    // The part, but of another file by its validator.
    #expect(
      await rig.engine.takeBack(request.id, range: parts[2].range, from: try rig.loaded(parts[2].range), address: parts[2].url, status: 206,
        headers: rig.answer(parts[2].range, etag: "\"v2\"")) == .refused(.changed))
    // From an address in the same network, where the system was led without anyone checking.
    let local = try #require(URL(string: "http://192.168.1.1/disk.img"))
    #expect(
      await rig.engine.takeBack(request.id, range: parts[3].range, from: try rig.loaded(parts[3].range), address: local, status: 206,
        headers: rig.answer(parts[3].range)) == .refused(.localAddress(host: "192.168.1.1")))
    // A file shorter than its part.
    if parts.count > 4 {
      let short = try rig.loaded(parts[4].range.lowerBound..<parts[4].range.upperBound - 10)
      #expect(
        await rig.engine.takeBack(request.id, range: parts[4].range, from: short, address: parts[4].url, status: 206, headers: rig.answer(parts[4].range))
          == .refused(.cutOff))
    }
    // The rest the system won't load after all.
    for part in parts.dropFirst(5) { await rig.engine.giveBack(request.id, range: part.range) }
    #expect(await rig.engine.lent(request.id).isEmpty)
    await rig.engine.setSpeedLimit(nil, for: request.id)
    // Its own connections load all of it, and none of the wrong bytes is in the file.
    let status = try await rig.engine.finished(request.id)
    #expect(status.state == .done)
    // Without its own limit any more, which the apps show too.
    #expect(status.speedLimit == nil)
    #expect(try Data(contentsOf: try #require(status.file)) == TestServer.content(Int(Self.size)))
  }

  @Test func aPausedDownloadIsntLent() async throws {
    let rig = try await Rig()
    defer { rig.close() }
    let request = try await rig.started()
    await rig.engine.pause(request.id)
    #expect(await rig.engine.handOff(request.id) == nil)
    #expect(await rig.engine.lent(request.id).isEmpty)
    await rig.engine.remove(request.id)
  }
}
