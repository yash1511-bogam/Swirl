import Foundation
import NetworkRoute
import Testing
@testable import MediaKit

/// On Android and Linux, yt-dlp only gets what its run names (ytdlp-sandbox.c, and Swirl's guard as tools/ytdlp). These check
/// that what the engine starts it with names, of the engine's own files, only its folder for videos: never the library, the saved
/// passwords, the settings or the downloads. Nothing here leaves this device.
@Suite("What yt-dlp is started with", .timeLimit(.minutes(1)))
struct YTDLPStartTests {
  /// The engine's data folder as the apps and the server lay it out, with its media folder inside.
  struct Folders {
    let engine = FileManager.default.temporaryDirectory.appending(path: "engine-\(UUID().uuidString)", directoryHint: .isDirectory)
    var media: URL { engine.appending(path: "Media", directoryHint: .isDirectory) }
    var scratch: URL { media.appending(path: "Scratch/\(UUID().uuidString)", directoryHint: .isDirectory) }
    var download: URL { media.appending(path: "Unfinished/\(UUID().uuidString)", directoryHint: .isDirectory) }
    var lookup: URL { media.appending(path: "Lookups/\(UUID().uuidString)") }

    /// Whether every mention of the engine's folder in `text` is of its media folder.
    func namesOnlyMedia(_ text: String) -> Bool {
      var rest = Substring(text)
      while let found = rest.range(of: engine.path) {
        guard rest[found.lowerBound...].hasPrefix(media.path + "/") else { return false }
        rest = rest[found.upperBound...]
      }
      return true
    }
  }

  @Test func itsFoldersAreItsOwn() async throws {
    let router = NetworkRouter(watchesNetworks: false)
    let relay = LocalRelay(router: router)
    defer { relay.stop() }
    let way = try await MediaWay.current(router: router, relay: relay)
    let folders = Folders()
    defer { try? FileManager.default.removeItem(at: folders.engine) }
    let runner = MediaRunner(folder: folders.media, tools: folders.media)
    let scratch = folders.scratch, download = folders.download, lookup = folders.lookup
    let values = await runner.ytdlpEnvironment(folder: download, way: way, scratch: scratch, reading: lookup, seconds: MediaRunner.lookupSeconds)
    // The way out is the relay's, as for every run.
    for (name, value) in way.environment { #expect(values[name] == value, "\(name)") }
    #if os(Android) || os(Linux)
    #expect(values["HOME"] == scratch.path)
    #expect(values["TMPDIR"] == scratch.path)
    #expect(values["SWIRL_SCRATCH"] == scratch.path)
    #expect(values["SWIRL_FOLDER"] == download.path)
    #expect(values["SWIRL_CACHE"] == folders.media.appending(path: "Cache").path)
    #expect(values["SWIRL_READ"] == lookup.path)
    #expect(values["SWIRL_TIME"] == "600")
    for (name, value) in values { #expect(folders.namesOnlyMedia(value), "\(name)=\(value)") }
    // Nor where the engine keeps its home, which is its data folder there.
    #expect(!values.values.contains(NSHomeDirectory()))
    // A lookup has no download's folder, reads no lookup, and the guard's own limit holds for a download.
    let looking = await runner.ytdlpEnvironment(folder: nil, way: way, scratch: scratch, reading: nil, seconds: nil)
    #expect(looking["SWIRL_FOLDER"] == nil)
    #expect(looking["SWIRL_READ"] == nil)
    #expect(looking["SWIRL_TIME"] == nil)
    #else
    // Elsewhere yt-dlp runs as before: the Mac's media service, or inside the app on iOS.
    #expect(values["SWIRL_SCRATCH"] == nil)
    #expect(values["SWIRL_READ"] == nil)
    #endif
  }

  @Test func itsArgumentsNameOnlyItsFolders() throws {
    let folders = Folders()
    let tools = MediaTools(bundled: folders.engine.appending(path: "Tools"), updates: folders.media.appending(path: "Updates"))
    let download = folders.download, lookup = folders.lookup
    var options = MediaOptions()
    options.kind = .video
    let job = MediaJob(id: UUID().uuidString, url: "https://example.org/v", options: options, isCompatible: true, bytesPerSecond: nil)
    let url = try #require(URL(string: "https://example.org/v"))
    let arguments =
      YTDLP.common(tools: tools, cache: folders.media.appending(path: "Cache")) + YTDLP.downloadArguments(job, url: url, folder: download, details: lookup)
    // The tools are the app's own and live beside the media folder; `--js-runtimes` names its QuickJS after a prefix.
    let toolsPath = folders.engine.appending(path: "Tools").path
    for argument in arguments where argument.contains(folders.engine.path) {
      #expect(folders.namesOnlyMedia(argument.replacingOccurrences(of: toolsPath, with: "")), "\(argument)")
    }
    #expect(arguments.contains(download.path))
    #expect(arguments.contains(lookup.path))
  }
}
