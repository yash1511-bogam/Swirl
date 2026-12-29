import Foundation
import Network
import Testing
@testable import TorrentEngine

/// Servers can send anything, and as much as they like.
@Suite("Limited loading", .timeLimit(.minutes(1)))
struct LimitedLoaderTests {
  /// A web server on this Mac that answers everything the same way.
  private static func server(_ answer: Data) async throws -> (NWListener, URL) {
    let listener = try NWListener(using: .tcp)
    listener.newConnectionHandler = { connection in
      connection.start(queue: .global())
      connection.receive(minimumIncompleteLength: 1, maximumLength: 8_192) { _, _, _, _ in
        connection.send(content: answer, isComplete: true, completion: .contentProcessed { _ in connection.cancel() })
      }
    }
    let (ready, continuation) = AsyncStream<UInt16>.makeStream()
    listener.stateUpdateHandler = { [weak listener] in if case .ready = $0, let port = listener?.port { continuation.yield(port.rawValue) } }
    listener.start(queue: .global())
    let port = try #require(await ready.first { _ in true })
    return (listener, URL(string: "http://127.0.0.1:\(port)/file")!)
  }

  private static func page(_ body: Data, _ headers: String = "") -> Data { Data("HTTP/1.1 200 OK\r\nConnection: close\r\n\(headers)\r\n".utf8) + body }

  @Test func loadsWhatFits() async throws {
    let (listener, url) = try await Self.server(Self.page(Data(repeating: 7, count: 50_000)))
    defer { listener.cancel() }
    #expect(try await LimitedLoader.load(url, limit: 50_000).0.count == 50_000)
  }

  /// With and without saying so beforehand.
  @Test(arguments: ["", "Content-Length: 5000000\r\n"]) func stopsAtTheLimit(headers: String) async throws {
    let (listener, url) = try await Self.server(Self.page(Data(count: 5_000_000), headers))
    defer { listener.cancel() }
    await #expect(throws: LimitedLoader.Problem.self) { _ = try await LimitedLoader.load(url, limit: 100_000) }
  }

  /// 20 KB that unpack to 20 MB.
  @Test func countsWhatIsUnpacked() async throws {
    let file = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString), packed = Pipe(), gzip = Process()
    try Data(count: 20 << 20).write(to: file)
    defer { try? FileManager.default.removeItem(at: file) }
    gzip.executableURL = URL(filePath: "/usr/bin/gzip")
    gzip.arguments = ["-c", file.path]
    gzip.standardOutput = packed
    try gzip.run()
    let body = packed.fileHandleForReading.readDataToEndOfFile()
    #expect(body.count < 100_000)
    let (listener, url) = try await Self.server(Self.page(body, "Content-Encoding: gzip\r\nContent-Length: \(body.count)\r\n"))
    defer { listener.cancel() }
    await #expect(throws: LimitedLoader.Problem.self) { _ = try await LimitedLoader.load(url, limit: LimitedLoader.trackerLimit) }
  }

  @Test func endsWhenItIsCancelled() async throws {
    let (listener, url) = try await Self.server(Data())
    defer { listener.cancel() }
    for pause in [0, 0, 0, 1, 5, 20] {
      let task = Task { try await LimitedLoader.load(url, limit: 1_000) }
      if pause > 0 { try await Task.sleep(for: .milliseconds(pause)) }
      task.cancel()
      _ = await task.result
    }
  }

  @Test func looksBeforeItLoads() async throws {
    struct Refused: Error {}
    let (listener, url) = try await Self.server(Self.page(Data(count: 1_000), "Content-Type: text/html\r\n"))
    defer { listener.cancel() }
    await #expect(throws: Refused.self) {
      _ = try await LimitedLoader.load(url, limit: 10_000) { if $0.mimeType == "text/html" { throw Refused() } }
    }
  }
}
