#if os(macOS)
import AVFoundation
import Foundation
import NetworkRoute
import Testing
@testable import MediaKit

/// Really downloads a film that's free to share, with the Mac's own tools. It needs the internet and some patience, so it
/// only runs when asked: MEDIA_TEST_TOOLS=$PWD/../../Vendor/MediaTools swift test --filter RealDownloadTests
@Suite("Real downloads", .enabled(if: ProcessInfo.processInfo.environment["MEDIA_TEST_TOOLS"] != nil), .timeLimit(.minutes(10)))
struct RealDownloadTests {
  /// Its smallest version is Theora, which doesn't fit into an MP4.
  @Test func makesAnMP4OfAnythingItGets() async throws {
    let tools = try #require(ProcessInfo.processInfo.environment["MEDIA_TEST_TOOLS"])
    let folder = FileManager.default.temporaryDirectory.appending(path: "real-\(UUID().uuidString)", directoryHint: .isDirectory)
    defer { try? FileManager.default.removeItem(at: folder) }
    let runner = MediaRunner(folder: folder, tools: URL(filePath: tools))
    // Through a relay of the test's own, the way the app hands it to the service.
    let router = NetworkRouter(watchesNetworks: false)
    let relay = LocalRelay(router: router)
    defer { relay.stop() }
    let way = try await MediaWay.current(router: router, relay: relay)
    let link = "https://archive.org/details/BigBuckBunny_124"
    let info = try await runner.info(for: link, through: way)
    var options = MediaOptions()
    options.maxHeight = try #require(info.qualities.last?.height)
    let job = MediaJob(
      id: UUID().uuidString, url: link, options: options, isCompatible: info.isCompatible(maxHeight: options.maxHeight), lookup: info.lookup)
    let file = try await runner.download(job, through: way) { _ in }
    #expect(file.pathExtension == "mp4")
    let film = AVURLAsset(url: file)
    #expect(try await film.load(.isPlayable))
    #expect(abs(try await film.load(.duration).seconds - (info.duration ?? 0)) < 5)
  }
}
#endif
