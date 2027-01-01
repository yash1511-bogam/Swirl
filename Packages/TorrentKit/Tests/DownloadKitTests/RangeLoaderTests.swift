import Foundation
import Testing

@testable import DownloadKit

/// Web seeds: parts of a torrent's files from web servers, whose addresses come from whoever made the torrent.
@Suite("Web seeds")
struct RangeLoaderTests {
  private func makeLoader(_ server: TestServer, names: [String: [String]] = [:]) -> WebRangeLoader {
    var limits = WebRangeLoader.Limits()
    limits.stall = .seconds(5)
    return WebRangeLoader(network: server.network(names: names), limits: limits)
  }

  @Test func partsOfAFileOf100GB() async throws {
    let server = try await TestServer.start()
    defer { server.stop() }
    let size: Int64 = 100 << 30
    server.route("seed.example") { request in
      guard request.path == "/big.iso" else { return TestServer.Response(status: 404) }
      return TestServer.file(request, size: size)
    }
    let loader = makeLoader(server)
    defer { loader.close() }
    let url = try #require(URL(string: "http://seed.example/big.iso"))
    let last = try await loader.load(size - 100..<size, of: url, size: size)
    #expect(last.data == Data((size - 100..<size).map(TestServer.byte)))
    #expect(last.size == size)
    #expect(last.validator == DownloadValidator(etag: "\"v1\""))
    // With the validator, it has to be the same file still.
    let first = try await loader.load(0..<16_384, of: url, size: size, validator: last.validator)
    #expect(first.data == TestServer.content(16_384))
    let asked = server.requests(to: "seed.example")
    #expect(asked.last?["if-range"] == "\"v1\"")
    #expect(asked.last?["range"] == "bytes=0-16383")
    // Nothing that signs in, or that says where the person was, goes with it.
    #expect(asked.allSatisfy { $0["cookie"] == nil && $0["authorization"] == nil && $0["referer"] == nil })
  }

  @Test func whatServersSendInsteadOfThePart() async throws {
    let server = try await TestServer.start()
    defer { server.stop() }
    server.route("seed.example") { request in
      switch request.path {
      case "/small.bin":
        // Ignores ranges, but is small enough to cut the part out of.
        return TestServer.Response(body: .generated(0..<(512 << 10), TestServer.byte))
      case "/large.bin":
        return TestServer.Response(body: .generated(0..<(4 << 20), TestServer.byte))
      case "/elsewhere.bin":
        return TestServer.Response(status: 206, headers: ["Content-Range": "bytes 0-99/1000"], body: .generated(0..<100, TestServer.byte))
      case "/longer.bin":
        return TestServer.Response(status: 206, headers: ["Content-Range": "bytes 100-199/1000"], body: .generated(100..<400, TestServer.byte))
      case "/packed.bin":
        var response = TestServer.file(request, size: 1_000)
        response.headers["Content-Encoding"] = "exi"
        return response
      case "/busy.bin":
        return TestServer.Response(status: 503, headers: ["Retry-After": "7"])
      case "/changed.bin":
        return TestServer.file(request, size: 1_000, etag: "\"v2\"")
      case "/short.bin":
        var response = TestServer.file(request, size: 1_000)
        response.sendsLength = false
        response.cutAfter = 50
        return response
      default:
        return TestServer.Response(status: 404)
      }
    }
    let loader = makeLoader(server)
    defer { loader.close() }
    func failure(_ path: String, _ range: Range<Int64> = 100..<200, size: Int64? = nil, validator: DownloadValidator? = nil) async throws
      -> WebRangeLoader.Failure?
    {
      let url = try #require(URL(string: "http://seed.example" + path))
      do {
        _ = try await loader.load(range, of: url, size: size, validator: validator)
        return nil
      } catch let failure as WebRangeLoader.Failure {
        return failure
      }
    }
    let small = try await loader.load(100..<200, of: try #require(URL(string: "http://seed.example/small.bin")))
    #expect(small.data == Data((100..<200).map(TestServer.byte)))
    #expect(try await failure("/large.bin")?.error == .ignoresRanges)
    #expect(try await failure("/elsewhere.bin")?.error == .wrongAnswer)
    #expect(try await failure("/longer.bin")?.error == .tooMuch)
    #expect(try await failure("/packed.bin")?.error == .wrongAnswer)
    let busy = try await failure("/busy.bin")
    #expect(busy?.error == .busy)
    #expect(busy?.retryAfter == 7)
    #expect(try await failure("/changed.bin", validator: DownloadValidator(etag: "\"v1\""))?.error == .changed)
    #expect(try await failure("/changed.bin", size: 2_000)?.error == .changed)
    #expect(try await failure("/missing.bin")?.error == .notFound)
    let short = try await failure("/short.bin", 0..<100)
    #expect(short?.error == .cutOff)
    #expect(short?.received == 50)
    // A part beyond the end isn't even asked for.
    let before = server.requests(to: "seed.example").count
    #expect(try await failure("/small.bin", 0..<200, size: 100)?.error == .wrongAnswer)
    #expect(server.requests(to: "seed.example").count == before)
  }

  @Test func redirectsAreCheckedEveryTime() async throws {
    let server = try await TestServer.start()
    defer { server.stop() }
    server.route("seed.example") { request in
      switch request.path {
      case "/local": TestServer.Response(status: 302, headers: ["Location": "http://127.0.0.1/x"])
      case "/rebind": TestServer.Response(status: 307, headers: ["Location": "http://rebind.example/x"])
      case "/ftp": TestServer.Response(status: 301, headers: ["Location": "ftp://seed.example/x"])
      case "/loop": TestServer.Response(status: 302, headers: ["Location": "/loop"])
      case "/moved": TestServer.Response(status: 301, headers: ["Location": "http://cdn.example/file.bin", "Set-Cookie": "id=1"])
      default: TestServer.Response(status: 404)
      }
    }
    server.route("cdn.example") { request in TestServer.file(request, size: 1_000) }
    let loader = makeLoader(server, names: ["rebind.example": ["192.168.0.1"]])
    defer { loader.close() }
    func refusal(_ path: String) async throws -> DownloadError? {
      let url = try #require(URL(string: "http://seed.example" + path))
      do {
        _ = try await loader.load(0..<100, of: url)
        return nil
      } catch let failure as WebRangeLoader.Failure {
        return failure.error
      }
    }
    #expect(try await refusal("/local") == .localAddress(host: "127.0.0.1"))
    #expect(try await refusal("/rebind") == .localAddress(host: "rebind.example"))
    #expect(try await refusal("/ftp") == .unsupported(scheme: "ftp"))
    #expect(try await refusal("/loop") == .tooManyRedirects)
    #expect(server.requests(to: "seed.example").filter { $0.path == "/loop" }.count == 6)
    #expect(server.requests(to: "127.0.0.1").isEmpty)
    #expect(server.requests(to: "rebind.example").isEmpty)
    let moved = try await loader.load(0..<100, of: try #require(URL(string: "http://seed.example/moved")))
    #expect(moved.data == TestServer.content(100))
    // A cookie a server sets isn't kept, and goes nowhere.
    #expect(server.requests(to: "cdn.example").allSatisfy { $0["cookie"] == nil })
  }

  /// BEP 17: an address that says itself which bytes it wants, and an answer that has to be exactly that long.
  @Test func wholeAnswersOfAKnownLength() async throws {
    let server = try await TestServer.start()
    defer { server.stop() }
    server.route("seed.example") { request in
      switch request.path {
      case "/seed?piece=1": TestServer.Response(body: .generated(0..<1_000, TestServer.byte))
      case "/seed?piece=2": TestServer.Response(body: .generated(0..<2_000, TestServer.byte))
      case "/seed?piece=3": TestServer.Response(body: .generated(0..<500, TestServer.byte))
      default: TestServer.Response(status: 404)
      }
    }
    let loader = makeLoader(server)
    defer { loader.close() }
    func url(_ piece: Int) throws -> URL { try #require(URL(string: "http://seed.example/seed?piece=\(piece)")) }
    let part = try await loader.loadWhole(try url(1), length: 1_000)
    #expect(part.data == TestServer.content(1_000))
    #expect(server.requests(to: "seed.example").first?["range"] == nil)
    await #expect(throws: WebRangeLoader.Failure.self) { try await loader.loadWhole(try url(2), length: 1_000) }
    await #expect(throws: WebRangeLoader.Failure.self) { try await loader.loadWhole(try url(3), length: 1_000) }
    await #expect(throws: WebRangeLoader.Failure.self) { try await loader.loadWhole(try url(1), length: 0) }
  }
}
