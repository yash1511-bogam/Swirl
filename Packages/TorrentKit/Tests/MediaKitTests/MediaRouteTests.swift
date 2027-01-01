import Foundation
import NetworkRoute
import Testing
@testable import MediaKit

/// yt-dlp and FFmpeg can't be told the route, so they always go through the relay, which applies it. Nothing here leaves
/// this device.
@Suite("The tools' way out", .timeLimit(.minutes(1)))
struct MediaRouteTests {
  @Test func theWayIsTheRelay() async throws {
    let router = NetworkRouter(watchesNetworks: false)
    let relay = LocalRelay(router: router)
    defer { relay.stop() }
    let way = try await MediaWay.current(router: router, relay: relay)
    let port = try #require(relay.port)
    let proxy = try #require(way.environment["http_proxy"])
    #expect(proxy.hasPrefix("http://mediaTools:"))
    #expect(proxy.hasSuffix("@127.0.0.1:\(port)"))
    for name in ["https_proxy", "all_proxy", "HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY"] { #expect(way.environment[name] == proxy, "\(name)") }
    #expect(way.environment["no_proxy"] == "localhost,127.0.0.1,::1")
    // FFmpeg only takes an HTTP proxy, and yt-dlp hands it on, so both get this one.
    #expect(way.arguments == ["--proxy", proxy])
    #expect(way.sandboxAddress == "localhost:\(port)")
    #expect(way.updates.port == port)
    #expect(way.updates.username == "mediaUpdates")
    // The relay's password is in it, but never in what's written about it.
    let password = String(proxy.dropFirst("http://mediaTools:".count).prefix { $0 != "@" })
    #expect(!password.isEmpty)
    #expect(!String(describing: way).contains(password))
    #expect(!String(reflecting: way).contains(password))
    // It goes to the Mac's media service as JSON, and arrives the same.
    #expect(try JSONDecoder().decode(MediaWay.self, from: JSONEncoder().encode(way)) == way)
  }

  @Test func ytdlpAndFFmpegAreStartedWithIt() async throws {
    let router = NetworkRouter(watchesNetworks: false)
    let relay = LocalRelay(router: router)
    defer { relay.stop() }
    let way = try await MediaWay.current(router: router, relay: relay)
    let folder = FileManager.default.temporaryDirectory.appending(path: "route-\(UUID().uuidString)", directoryHint: .isDirectory)
    defer { try? FileManager.default.removeItem(at: folder) }
    let runner = MediaRunner(folder: folder, tools: folder)
    let web = await runner.environment(.web(folder, way))
    for (name, value) in way.environment { #expect(web[name] == value, "\(name)") }
    #if os(macOS) || os(Linux)
    // FFmpeg's sandbox lets it reach the relay and nothing else, and the system checks the sites' certificates for it. On
    // Linux, Swirl's guard reads the same (ToolGuardTests).
    #expect(web["SWIRL_ADDRESS"] == way.sandboxAddress)
    #expect(web["SWIRL_SECURE"] == "yes")
    #expect(web["SWIRL_FOLDER"] == folder.path)
    #endif
    // Joining what comes through pipes needs no way out at all.
    let none = await runner.environment(.none)
    #expect(none["http_proxy"] == nil)
    #expect(none["https_proxy"] == nil)
    #if os(macOS) || os(Linux)
    #expect(none["SWIRL_ADDRESS"] == nil)
    #expect(none["SWIRL_SECURE"] == nil)
    #endif
    // Inside the app on iOS, yt-dlp can't have an environment of its own.
    #if os(iOS)
    #expect(MediaRunner.wayArguments(way) == way.arguments)
    #else
    #expect(MediaRunner.wayArguments(way).isEmpty)
    #endif
  }

  @Test func offOrWaitingTheyDontStart() async throws {
    let router = NetworkRouter(rules: RouteRules(kinds: [.mediaTools: .off]), watchesNetworks: false)
    let relay = LocalRelay(router: router)
    defer { relay.stop() }
    await #expect(throws: MediaError.route(RouteOff.chosen.description, waits: false)) { _ = try await MediaWay.current(router: router, relay: relay) }
    #expect(relay.port == nil)
    // Without the VPN that's required, it waits, and says why once that takes too long.
    router.configure(RouteRules(everything: .vpn))
    await #expect(throws: MediaError.route(RouteWait.lookingForNetworks.description, waits: true)) {
      _ = try await MediaWay.current(router: router, relay: relay, waitingAtMost: .milliseconds(50))
    }
    #expect(relay.port == nil)
    #expect(!MediaError.route("", waits: false).isTemporary)
    #expect(MediaError.route("", waits: true).isTemporary)
    #expect(MediaError.network.isTemporary)
  }

  /// FFmpeg on a Mac only reads what the app serves there, and the system's player only files on this device.
  @Test func playingStaysOnThisDevice() async throws {
    #if canImport(AVFoundation)
    let address = try #require(URL(string: "https://example.org/film.mkv"))
    #expect(await MediaFile.info(of: address) == nil)
    #if os(macOS)
    let shape = MediaShape(
      description: """
        Input #0, matroska,webm, from 'https://example.org/film.mkv':
          Duration: 00:10:00.00, start: 0.000000, bitrate: 2078 kb/s
          Stream #0:0: Video: hevc (Main 10), yuv420p10le(tv, bt709), 1920x804 [SAR 1:1 DAR 160:67], 24 fps, 24 tbr, 1k tbn (default)
          Stream #0:1: Audio: aac (LC), 48000 Hz, stereo, fltp (default)
        """)
    let plan = try #require(PlaybackPlan(shape))
    let playback = LivePlayback(address, shape, plan) { _ in throw MediaError.notStreamable } close: { _ in }
    await #expect(throws: MediaError.invalidURL) { _ = try await playback.start() }
    #endif
    #endif
  }
}
