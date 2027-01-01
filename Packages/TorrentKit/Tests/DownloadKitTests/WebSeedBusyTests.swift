import Foundation
import Testing

@testable import DownloadKit

/// BEP 17: a busy script says in the body of its 503 how many seconds to wait. Only a short number counts, a day at most.
@Suite("Busy scripts")
struct WebSeedBusyTests {
  @Test func theWaitInABusyAnswer() async throws {
    let server = try await TestServer.start()
    defer { server.stop() }
    let bodies: [String: (body: String, headers: [String: String])] = [
      "/seven": ("7", [:]), "/spaced": ("  12\r\n", [:]), "/words": ("soon", [:]), "/huge": ("99999999999", [:]),
      "/long": (String(repeating: "1", count: 1_000), [:]), "/header": ("5", ["Retry-After": "30"]), "/negative": ("-3", [:]),
    ]
    server.route("script.example") { request in
      guard let answer = bodies[request.path] else { return TestServer.Response(status: 404) }
      return TestServer.Response(status: 503, headers: answer.headers, body: .data(Data(answer.body.utf8)))
    }
    var limits = WebRangeLoader.Limits()
    limits.stall = .seconds(5)
    let loader = WebRangeLoader(network: server.network(), limits: limits)
    defer { loader.close() }
    func wait(_ path: String) async throws -> TimeInterval? {
      do {
        _ = try await loader.loadWhole(try #require(URL(string: "http://script.example" + path)), length: 100)
        Issue.record("\(path) was taken as an answer")
        return nil
      } catch let failure as WebRangeLoader.Failure {
        #expect(failure.error == .busy)
        return failure.retryAfter
      }
    }
    #expect(try await wait("/seven") == 7)
    #expect(try await wait("/spaced") == 12)
    #expect(try await wait("/words") == nil)
    #expect(try await wait("/huge") == 86_400)
    #expect(try await wait("/long") == nil)
    // The header says it the usual way, and counts first.
    #expect(try await wait("/header") == 30)
    #expect(try await wait("/negative") == nil)
  }
}
