import Foundation
import Testing

@testable import MediaKit

/// Files from other apps get links of their own, which must never lead to anything else on the device.
struct SharedMediaTests {
  private let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
  private var shared: SharedMedia { SharedMedia(folder: root.appending(path: "Shared", directoryHint: .isDirectory)) }

  private func file(_ name: String, _ text: String = "x") throws -> URL {
    let folder = root.appending(path: UUID().uuidString, directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let file = folder.appending(path: name)
    try Data(text.utf8).write(to: file)
    return file
  }

  @Test func aFileIsKeptUnderItsName() throws {
    defer { try? FileManager.default.removeItem(at: root) }
    let original = try file("Our trip – day 1 #ü%.mp4", "film"), link = try shared.take(original)
    #expect(SharedMedia.isShared(link))
    #expect(SharedMedia.name(of: link) == "Our trip – day 1 #ü%.mp4")
    let kept = try #require(shared.file(for: link))
    #expect(try String(contentsOf: kept, encoding: .utf8) == "film")
    // The other app's own file stays where it is.
    #expect(FileManager.default.fileExists(atPath: original.path))
    shared.discard(link)
    #expect(shared.file(for: link) == nil)
  }

  @Test func aCopyMadeForThisIsMoved() throws {
    defer { try? FileManager.default.removeItem(at: root) }
    let copy = try file("a.mp3")
    _ = try shared.take(copy, moving: true)
    #expect(!FileManager.default.fileExists(atPath: copy.path))
  }

  @Test func noLinkLeadsAnywhereElse() throws {
    defer { try? FileManager.default.removeItem(at: root) }
    let secret = root.appending(path: "secret.txt"), id = UUID().uuidString
    try FileManager.default.createDirectory(at: shared.folder.appending(path: id), withIntermediateDirectories: true)
    try Data("secret".utf8).write(to: secret)
    for link in ["swirl-shared://\(id)/..%2F..%2Fsecret.txt", "swirl-shared://../secret.txt", "swirl-shared://\(id)/..", "swirl-shared:///etc/hosts", "file://\(secret.path)", secret.path] {
      #expect(shared.file(for: link) == nil, "\(link)")
      shared.discard(link)
    }
    #expect(FileManager.default.fileExists(atPath: secret.path))
    // Nor are they taken for something on the web.
    #expect(PastedLinks("swirl-shared://\(id)/a.mp4").links.isEmpty)
    #expect(YTDLP.webURL("swirl-shared://\(id)/a.mp4") == nil)
  }

  @Test func strangeNamesAreMadeSafe() throws {
    defer { try? FileManager.default.removeItem(at: root) }
    for (given, wanted) in [("../../a.mp4", ".. .. a.mp4"), ("..", "Media"), ("", "Media"), ("a\nb.mp4", "a b.mp4")] {
      let link = try shared.take(try file("source"), named: given)
      #expect(SharedMedia.name(of: link) == wanted)
      #expect(shared.file(for: link)?.deletingLastPathComponent().deletingLastPathComponent().standardizedFileURL == shared.folder.standardizedFileURL)
    }
    let long = try shared.take(try file("source"), named: String(repeating: "ü", count: 300) + ".mp4")
    #expect(SharedMedia.name(of: long)?.hasSuffix(".mp4") == true)
    #expect(shared.file(for: long) != nil)
  }

  @Test func whatNobodyWantedGoes() throws {
    defer { try? FileManager.default.removeItem(at: root) }
    let kept = try shared.take(try file("a.mp4")), left = try shared.take(try file("b.mp4"))
    shared.discardAll(except: [kept, "https://example.org/a"])
    #expect(shared.file(for: kept) != nil)
    #expect(shared.file(for: left) == nil)
  }

  @Test func aNameAloneIsNotEnough() throws {
    defer { try? FileManager.default.removeItem(at: root) }
    #expect(!SharedMedia.beginsLikeMedia(try file("broken.mp4", "this is no film")))
    #expect(!SharedMedia.beginsLikeMedia(try file("empty.mp3", "")))
    #expect(!SharedMedia.beginsLikeMedia(root.appending(path: "missing.mp4")))
    #expect(SharedMedia.beginsLikeMedia(try file("a.mp4", "\u{0}\u{0}\u{0} ftypisom")))
    #expect(SharedMedia.beginsLikeMedia(try file("a.ogg", "OggS")))
    #expect(SharedMedia.beginsLikeMedia(try file("a.mp3", "ID3")))
    #expect(SharedMedia.type(of: "a.OPUS") == "audio/opus")
    #expect(SharedMedia.type(of: "a.mkv") == "video/mkv")
  }

  @Test func mediaIsKnownByItsName() {
    #expect(["a.MP4", "b.mkv", "c.opus", "d.flac"].allSatisfy(SharedMedia.isMedia))
    #expect(!["a.torrent", "b.pdf", "mp4", ""].contains(where: SharedMedia.isMedia))
    #expect(SharedMedia.links(in: "swirl-shared://a/b\nhttps://x.org\n") == ["swirl-shared://a/b"])
  }
}
