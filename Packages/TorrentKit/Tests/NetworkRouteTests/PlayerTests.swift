import Foundation
import Testing
@testable import NetworkRoute

/// Players that only open an address get one of the relay's, and so does every part of a playlist: nothing they load goes
/// around the route.
@Suite("Players", .timeLimit(.minutes(1)))
struct PlayerTests {
  @Test func addressesKeepTheirPath() throws {
    let url = try #require(URL(string: "https://user:pw@cdn.example.com:8443/a/b/video.m3u8?t=1#start"))
    let mapped = try #require(RelayAccess.playerURL(for: url, port: 5000, token: "tok"))
    #expect(mapped.absoluteString == "http://127.0.0.1:5000/tok/https/cdn.example.com%3A8443/a/b/video.m3u8?t=1")
    let address = try #require(URL(string: "http://[2001:db8::1]/x"))
    let six = try #require(RelayAccess.playerURL(for: address, port: 5000, token: "tok"))
    #expect(six.absoluteString == "http://127.0.0.1:5000/tok/http/%5B2001%3Adb8%3A%3A1%5D/x")
    let ftp = try #require(URL(string: "ftp://example.com/x")), file = try #require(URL(string: "file:///tmp/x"))
    #expect(RelayAccess.playerURL(for: ftp, port: 5000, token: "tok") == nil)
    #expect(RelayAccess.playerURL(for: file, port: 5000, token: "tok") == nil)
  }

  @Test func rewritesHLS() throws {
    let base = try #require(URL(string: "https://cdn.example.com/live/main.m3u8"))
    let playlist = """
      #EXTM3U
      #EXT-X-KEY:METHOD=AES-128,URI="https://keys.example.com/k?id=1",IV=0x1
      #EXT-X-MAP:URI="init.mp4"
      #EXTINF:4.0,
      seg1.ts
      /other/seg2.ts\r
      https://cdn2.example.com/seg3.ts
      #EXT-X-SESSION-KEY:METHOD=SAMPLE-AES,URI="skd://key"
      #EXT-X-MEDIA:TYPE=AUDIO,URI="data:,nothing"
      #EXT-X-BROKEN:URI="https://evil.example.com/never-closed
      not a url at all
      """
    let mapped = Playlist.rewrite(playlist, format: .hls, base: base) { URL(string: "http://relay/" + $0.absoluteString) }
    // "\r\n" is one Character, so the lines are cut at the scalar "\n", and the one before it keeps its "\r".
    let lines = mapped.unicodeScalars.split(separator: "\n", omittingEmptySubsequences: false).map { String(Substring($0)) }
    try #require(lines.count == 11)
    #expect(lines[1] == "#EXT-X-KEY:METHOD=AES-128,URI=\"http://relay/https://keys.example.com/k?id=1\",IV=0x1")
    #expect(lines[2] == "#EXT-X-MAP:URI=\"http://relay/https://cdn.example.com/live/init.mp4\"")
    #expect(lines[4] == "http://relay/https://cdn.example.com/live/seg1.ts")
    #expect(lines[5] == "http://relay/https://cdn.example.com/other/seg2.ts\r")
    #expect(lines[6] == "http://relay/https://cdn2.example.com/seg3.ts")
    #expect(lines[7] == "#EXT-X-SESSION-KEY:METHOD=SAMPLE-AES,URI=\"skd://key\"")
    #expect(lines[8] == "#EXT-X-MEDIA:TYPE=AUDIO,URI=\"data:,nothing\"")
    #expect(lines[9] == "#EXT-X-BROKEN:URI=\"\(Playlist.nowhere)\"")
    // Foundation may take even this as an address, with escapes: then it goes through the relay too.
    #expect(lines[10] == Playlist.nowhere || lines[10].hasPrefix("http://relay/"))
    #expect(!mapped.contains("evil.example.com"))
  }

  @Test func rewritesDASH() throws {
    let base = try #require(URL(string: "https://cdn.example.com/v/manifest.mpd"))
    let manifest = "<MPD xmlns:xsi = \"http://www.w3.org/2001/XMLSchema-instance\"><BaseURL>https://cdn.example.com/v/</BaseURL>"
      + "<SegmentTemplate media=\"HTTP://other.example/$Number$.m4s?a=1&amp;b=2\"/>"
      + "<Segment media=\"relative/1.m4s\"/></MPD>"
    let mapped = Playlist.rewrite(manifest, format: .dash, base: base) { URL(string: "http://relay/x?u=" + $0.host()!) }
    #expect(mapped.contains("<BaseURL>http://relay/x?u=cdn.example.com</BaseURL>"))
    #expect(mapped.contains("media=\"http://relay/x?u=other.example\""))
    #expect(mapped.contains("media=\"relative/1.m4s\""))
    #expect(!mapped.contains("HTTP://other"))
    // A namespace's name is an address that nothing loads.
    #expect(mapped.contains("xmlns:xsi = \"http://www.w3.org/2001/XMLSchema-instance\""))
  }

  @Test func knowsPlaylists() throws {
    let url = try #require(URL(string: "https://x.example/a/stream"))
    #expect(Playlist.format(of: url, type: "application/vnd.apple.mpegURL; charset=utf-8") == .hls)
    let upper = try #require(URL(string: "https://x.example/a.M3U8"))
    #expect(Playlist.format(of: upper, type: nil) == .hls)
    #expect(Playlist.format(of: url, type: "application/dash+xml") == .dash)
    #expect(Playlist.format(of: url, type: "video/mp4") == nil)
  }

  /// A player's request through the relay, to a server on this Mac that sends a playlist and then a part of a video.
  @Test func loadsThroughTheRelay() async throws {
    let relay = LocalRelay(router: NetworkRouter(watchesNetworks: false))
    defer { relay.stop() }
    let origin = try await LoopbackServer.start { stream in
      guard let request = try? await HTTPHead.read(from: stream, limit: 16_384) else { return }
      let answer: String
      if request.head.start[1] == "/list.m3u8" {
        let body = "#EXTM3U\n#EXTINF:2,\npart.ts\n"
        answer = "HTTP/1.1 200 OK\r\nContent-Type: application/vnd.apple.mpegurl\r\nTransfer-Encoding: chunked\r\n\r\n"
          + String(body.utf8.count, radix: 16) + "\r\n" + body + "\r\n0\r\n\r\n"
      } else {
        let range = request.head.value("Range") ?? "none"
        answer = "HTTP/1.1 206 Partial Content\r\nContent-Length: \(range.utf8.count)\r\nLocation: /moved\r\n\r\n" + range
      }
      _ = try? await stream.send(Data(answer.utf8))
    }
    defer { origin.stop() }
    let access = try await relay.access(for: .playback)
    let origins = try ["list.m3u8", "part.ts", "moved"].map { name in try #require(URL(string: "http://127.0.0.1:\(origin.port)/\(name)")) }
    let list = try #require(access.playerURL(for: origins[0]))
    let playlist = try await Self.get(list, port: access.port)
    let part = try #require(access.playerURL(for: origins[1]))
    #expect(playlist.hasSuffix("#EXTM3U\n#EXTINF:2,\n\(part.absoluteString)\n"))
    let video = try await Self.get(part, port: access.port, extra: "Range: bytes=0-99\r\nCookie: secret\r\n")
    #expect(video.hasPrefix("HTTP/1.1 206"))
    #expect(video.hasSuffix("bytes=0-99"))
    let moved = try #require(access.playerURL(for: origins[2]))
    #expect(video.contains("Location: \(moved.absoluteString)\r\n"))
    // Without the token there's nothing.
    let guess = try #require(URL(string: "http://127.0.0.1:\(access.port)/guess/http/127.0.0.1%3A\(origin.port)/part.ts"))
    let stranger = try await Self.get(guess, port: access.port)
    #expect(stranger.hasPrefix("HTTP/1.1 404"))
  }

  static func get(_ url: URL, port: UInt16, extra: String = "") async throws -> String {
    let stream = try await dialLoopback(port)
    defer { stream.close() }
    let target = url.absoluteString.replacingOccurrences(of: "http://127.0.0.1:\(port)", with: "")
    try await stream.send(Data("GET \(target) HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\n\(extra)\r\n".utf8))
    return String(decoding: await readAll(stream), as: UTF8.self)
  }
}
