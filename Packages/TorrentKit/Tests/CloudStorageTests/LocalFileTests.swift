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
    await #expect(throws: (any Error).self) { try await URLSession.shared.data(from: address) }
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
