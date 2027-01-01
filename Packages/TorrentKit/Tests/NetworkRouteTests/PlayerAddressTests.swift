import Foundation
import Testing
@testable import NetworkRoute

/// What the players open: what's on this device as it is, the web only through the relay, and nothing at all while the
/// privacy settings say no.
@Suite("Player addresses", .timeLimit(.minutes(1)))
struct PlayerAddressTests {
  @Test func thisDeviceStaysAsItIs() async throws {
    // Even while everything else is off: these never leave the device.
    let (_, relay) = RelayTests.relay(RouteRules(everything: .off))
    defer { relay.stop() }
    for text in ["file:///tmp/film.mkv", "http://127.0.0.1:5000/stream/1", "http://[::1]:8080/a.m3u8", "http://localhost:9000/x"] {
      let url = try #require(URL(string: text))
      #expect(LocalRelay.isOnThisDevice(url), "\(text)")
      #expect(try await relay.playerAddress(for: url) == url)
    }
    #expect(relay.port == nil)
  }

  @Test func theWebGoesThroughTheRelay() async throws {
    let (_, relay) = RelayTests.relay()
    defer { relay.stop() }
    let url = try #require(URL(string: "http://cdn.example.com/v/film.m3u8?t=1"))
    #expect(!LocalRelay.isOnThisDevice(url))
    let relayed = try await relay.playerAddress(for: url)
    let port = try #require(relay.port)
    #expect(relayed.absoluteString == "http://127.0.0.1:\(port)/\(relay.token(for: .playback))/http/cdn.example.com/v/film.m3u8?t=1")
    // The relay gives players TLS on every system: Network.framework's on Apple's, TLSStream's elsewhere.
    let secure = try #require(URL(string: "https://cdn.example.com/v/film.m3u8?t=1"))
    let relayedSecure = try await relay.playerAddress(for: secure)
    #expect(relayedSecure.absoluteString == "http://127.0.0.1:\(port)/\(relay.token(for: .playback))/https/cdn.example.com/v/film.m3u8?t=1")
    // Names that only look like this device's are still on the web.
    let lookalike = try #require(URL(string: "http://127.0.0.1.example.com/film.mp4"))
    #expect(!LocalRelay.isOnThisDevice(lookalike))
  }

  @Test func offSaysSoWithoutStartingAnything() async throws {
    var rules = RouteRules()
    rules.kinds[.playback] = .off
    let (_, relay) = RelayTests.relay(rules)
    defer { relay.stop() }
    let url = try #require(URL(string: "http://cdn.example.com/film.mp4"))
    await #expect(throws: RouteError.off(.chosen)) { _ = try await relay.playerAddress(for: url) }
    #expect(relay.port == nil)
  }

  @Test func waitsForTheWayAndThenSaysWhy() async throws {
    let (_, relay) = RelayTests.relay(RouteRules(everything: .vpn), waiting: .milliseconds(200))
    defer { relay.stop() }
    let url = try #require(URL(string: "http://cdn.example.com/film.mp4"))
    do {
      _ = try await relay.playerAddress(for: url)
      Issue.record("It was given an address while the VPN wasn't there")
    } catch RouteError.notReady {
    } catch {
      Issue.record("Another error: \(error)")
    }
    #expect(relay.port == nil)
  }

  @Test func onlyWebAddresses() async throws {
    let (_, relay) = RelayTests.relay()
    defer { relay.stop() }
    for text in ["rtsp://camera.example.com/live", "ftp://example.com/film.mp4", "data:,nothing"] {
      let url = try #require(URL(string: text))
      await #expect(throws: RouteError.badDestination) { _ = try await relay.playerAddress(for: url) }
    }
    #expect(relay.port == nil)
  }
}
