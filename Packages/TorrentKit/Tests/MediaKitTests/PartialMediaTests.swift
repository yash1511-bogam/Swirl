import Foundation
import Testing

@testable import MediaKit

/// Play is only offered for a download that can really be played from what's there.
struct PartialMediaTests {
  private let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)

  private func atom(_ kind: String, _ size: Int, there: Int? = nil) -> Data {
    var data = withUnsafeBytes(of: UInt32(size).bigEndian) { Data($0) } + Data(kind.utf8)
    data += Data(count: (there ?? size) - 8)
    return data
  }

  private func arrive(_ files: [String: Data]) throws -> (file: URL, name: String)? {
    try? FileManager.default.removeItem(at: folder)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    for (name, data) in files { try data.write(to: folder.appending(path: name)) }
    defer { try? FileManager.default.removeItem(at: folder) }
    return PartialMedia.find(in: folder)
  }

  @Test func anMP4ThatSaysFirstWhereEverythingIs() throws {
    let start = atom("ftyp", 32) + atom("moov", 5_000) + atom("mdat", 9_000_000, there: 100_000)
    #expect(try arrive(["Film.mp4.part": start])?.name == "Film.mp4")
    // Its list hasn't arrived completely.
    #expect(try arrive(["Film.mp4.part": atom("ftyp", 32) + atom("moov", 5_000, there: 900)]) == nil)
  }

  @Test func anMP4ThatSaysItAtItsEndHasToWait() throws {
    #expect(try arrive(["Film.mp4.part": atom("ftyp", 32) + atom("free", 16) + atom("mdat", 9_000_000, there: 100_000)]) == nil)
  }

  @Test func aPictureWhoseSoundComesLaterHasToWait() throws {
    let start = atom("ftyp", 32) + atom("moov", 5_000) + atom("mdat", 9_000_000, there: 100_000)
    #expect(try arrive(["Film.f137.mp4.part": start]) == nil)
    #expect(try arrive(["Film.f137.mp4": start, "Film.f140.m4a.part": start]) == nil)
  }

  @Test func songsBeginAtOnce() throws {
    #expect(try arrive(["Song.mp3.part": Data("ID3".utf8) + Data(count: 500)])?.name == "Song.mp3")
    #expect(try arrive(["Song.mp3.part": Data("<html>".utf8)]) == nil)
    // Ones that need their end, or that nobody plays.
    #expect(try arrive(["Film.mkv.part": Data([0x1A, 0x45, 0xDF, 0xA3]) + Data(count: 500)]) == nil)
    #expect(try arrive([:]) == nil)
  }

  @Test func whatIsBeingMadeOfItDoesntCount() throws {
    let whole = atom("ftyp", 32) + atom("moov", 5_000) + atom("mdat", 100_000)
    #expect(try arrive(["Film.mp4": whole, "Film.temp.mp4": Data()])?.name == "Film.mp4")
  }
}
