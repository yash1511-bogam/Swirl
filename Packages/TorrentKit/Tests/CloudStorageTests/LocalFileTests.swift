import Foundation
import Testing

@testable import CloudStorage

/// A file on this device is given out the way the downloader expects it from a site.
struct LocalFileTests {
  @Test func itComesWholeAndInParts() async throws {
    let file = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + " ü.mp4")
    let bytes = Data((0..<5_000_000).map { UInt8(truncatingIfNeeded: $0 &* 31) })
    try bytes.write(to: file)
    defer { try? FileManager.default.removeItem(at: file) }
    let local = try LocalFile(file), playback = CloudPlayback()
    let address = try await playback.address(for: local.item, on: local, isForPlayer: false)
    #expect(address.host() == "127.0.0.1")

    let (whole, response) = try await URLSession.shared.data(from: address)
    #expect(whole == bytes)
    #expect((response as? HTTPURLResponse)?.mimeType == "video/mp4")

    var part = URLRequest(url: address)
    part.setValue("bytes=4000000-4000099", forHTTPHeaderField: "Range")
    let (some, answer) = try await URLSession.shared.data(for: part)
    #expect((answer as? HTTPURLResponse)?.statusCode == 206)
    #expect(some == bytes[4_000_000..<4_000_100])

    await playback.stop(address)
    // Whoever still has the address gets nothing more.
    let gone = try? await URLSession.shared.data(from: address)
    #expect((gone?.1 as? HTTPURLResponse)?.statusCode ?? 404 == 404)
    #expect(gone?.0.isEmpty ?? true)
  }

  /// What's asked for before it's there comes as soon as it is.
  @Test func aGrowingFileMakesPlayersWait() async throws {
    let file = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".mp3")
    let bytes = Data((0..<3_000_000).map { UInt8(truncatingIfNeeded: $0 &* 17) })
    try bytes.prefix(300_000).write(to: file)
    defer { try? FileManager.default.removeItem(at: file) }
    let growing = GrowingFile(try FileHandle(forReadingFrom: file), named: "Song.mp3", size: Int64(bytes.count))
    #expect(try await growing.read(growing.item, range: 1_000..<2_000) == bytes[1_000..<2_000])

    let playback = CloudPlayback(), address = try await playback.address(for: growing.item, on: growing, isForPlayer: false, type: "audio/mpeg")
    async let whole = URLSession.shared.data(from: address)
    try await Task.sleep(for: .milliseconds(500))
    let writer = try FileHandle(forWritingTo: file)
    try writer.seekToEnd()
    for start in stride(from: 300_000, to: bytes.count, by: 900_000) {
      try writer.write(contentsOf: bytes[start..<min(start + 900_000, bytes.count)])
      try await Task.sleep(for: .milliseconds(100))
    }
    try writer.close()
    // It's renamed and moved once it's done, and goes on all the same.
    try FileManager.default.removeItem(at: file)
    #expect(try await whole.0 == bytes)
    await playback.stop(address)
  }

  @Test func nothingCanBeChanged() async throws {
    let file = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".mp3")
    try Data("x".utf8).write(to: file)
    defer { try? FileManager.default.removeItem(at: file) }
    let local = try LocalFile(file)
    await #expect(throws: CloudError.readOnly) { try await local.delete(local.item) }
    #expect(FileManager.default.fileExists(atPath: file.path))
  }
}

#if os(macOS)
import AVFoundation

/// The system's own player with a real film of which only the beginning is there. It needs one, so it only runs when asked:
/// TEST_RUNNER_GROWING_FILM=/path/film.mp4 xcodebuild test … -only-testing:CloudStorageTests/GrowingFilmTests
@Suite(.enabled(if: ProcessInfo.processInfo.environment["GROWING_FILM"] != nil), .timeLimit(.minutes(1)))
struct GrowingFilmTests {
  @Test @MainActor func itPlaysBeforeAllOfItIsThere() async throws {
    let film = try Data(contentsOf: URL(filePath: try #require(ProcessInfo.processInfo.environment["GROWING_FILM"])))
    let file = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".mp4.part")
    try film.prefix(film.count / 5).write(to: file)
    defer { try? FileManager.default.removeItem(at: file) }
    let growing = GrowingFile(try FileHandle(forReadingFrom: file), named: "Film.mp4", size: Int64(film.count)), playback = CloudPlayback()
    let address = try await playback.address(for: growing.item, on: growing, isForPlayer: false, type: "video/mp4")
    let asset = AVURLAsset(url: address)
    #expect(try await asset.load(.isPlayable))
    #expect(try await asset.load(.duration).seconds > 30)
    let player = AVPlayer(playerItem: AVPlayerItem(asset: asset))
    player.isMuted = true
    player.play()
    for _ in 0..<60 where player.currentTime().seconds < 2 { try await Task.sleep(for: .milliseconds(250)) }
    #expect(player.currentTime().seconds >= 2, "It doesn't play: \(String(describing: player.currentItem?.error))")
    player.pause()
    await playback.stop(address)
  }
}
#endif
