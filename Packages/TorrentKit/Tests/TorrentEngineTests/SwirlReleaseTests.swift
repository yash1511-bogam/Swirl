import Foundation
import Testing
@testable import TorrentEngine

/// Which published version replaces the one that runs: only a higher build, never an older or the same one. The Mac and the
/// iPhone use these rules; Android has the same in Updates.kt, with its own tests.
@Suite("Updates")
struct SwirlReleaseTests {
  static func listed(_ tag: String, _ files: [String] = ["Swirl.dmg", "Swirl.ipa"], notes: String? = nil, draft: Bool = false, prerelease: Bool = false) -> String {
    let assets = files.map { #"{"name":"\#($0)","browser_download_url":"https://github.com/owner/Swirl/releases/download/\#(tag)/\#($0)"}"# }
    let body = notes.map { try! String(data: JSONEncoder().encode($0), encoding: .utf8)! } ?? "null"
    return #"{"tag_name":"\#(tag)","body":\#(body),"html_url":"https://github.com/owner/Swirl/releases/tag/\#(tag)","draft":\#(draft),"prerelease":\#(prerelease),"assets":[\#(assets.joined(separator: ","))]}"#
  }

  static func all(_ releases: String..., file: String = ".dmg") throws -> [SwirlRelease] {
    try SwirlRelease.all(from: Data("[\(releases.joined(separator: ","))]".utf8), file: file)
  }

  static func release(_ tag: String, build: Int) throws -> SwirlRelease {
    let file = try #require(URL(string: "https://github.com/owner/Swirl/releases/download/\(tag)/Swirl.dmg"))
    return try #require(SwirlRelease(tag: tag, notes: "<!-- build \(build) -->", download: file, page: file))
  }

  @Test func onlyAHigherBuildIsNewer() throws {
    let release = try Self.release("v0.30", build: 30)
    #expect(release.isNewer(than: "0.29", build: 29))
    #expect(!release.isNewer(than: "0.30", build: 30))
    #expect(!release.isNewer(than: "0.31", build: 31))
    // The version doesn't count against the build: it went from 1.0 down to 0.17.
    #expect(release.isNewer(than: "1.0", build: 16))
    #expect(!(try Self.release("v1.0", build: 16)).isNewer(than: "0.30", build: 30))
    #expect(!(try Self.release("v9.9.9", build: 29)).isNewer(than: "0.30", build: 30))
  }

  /// Only 0.21 and 0.21.001 have the same build, as they don't say which one they are. There the version decides, and the same
  /// version is never newer.
  @Test func theSameBuildIsNewerOnlyWithAHigherVersion() throws {
    let between = try #require(try Self.all(Self.listed("v0.21"), Self.listed("v0.21.001")).first)
    #expect(between.version == "0.21.001")
    #expect(between.build == 21)
    #expect(between.isNewer(than: "0.21", build: 21))
    #expect(!between.isNewer(than: "0.21.001", build: 21))
    #expect(!between.isNewer(than: "0.21.002", build: 21))
  }

  /// A copy built without a number goes by its version.
  @Test func aCopyWithoutABuildGoesByTheVersion() throws {
    let release = try Self.release("v0.30", build: 30)
    #expect(release.isNewer(than: "0.29", build: 0))
    #expect(!release.isNewer(than: "0.30", build: 0))
  }

  /// What can't be shown to be newer isn't offered at all: no build, a build of 0, or no version.
  @Test func releasesWithoutABuildAreLeftOut() throws {
    let file = try #require(URL(string: "https://example.org/Swirl.dmg"))
    #expect(SwirlRelease(tag: "v1.5", download: file, page: file) == nil)
    #expect(SwirlRelease(tag: "v0.30", notes: "<!-- build 0 -->", download: file, page: file) == nil)
    #expect(SwirlRelease(tag: "latest", notes: "<!-- build 99 -->", download: file, page: file) == nil)
    #expect(SwirlRelease(tag: "v0.30", notes: "<!-- build 99999999999999999999 -->", download: file, page: file)?.build == 30)
    let found = try Self.all(Self.listed("v2.0"), Self.listed("v0.29"), Self.listed("v3.1", notes: "Big\n\n<!-- build 31 -->"))
    #expect(found.map(\.version) == ["3.1", "0.29"])
  }

  /// The newest build comes first, whatever the order and the versions in the list, and drafts, pre-releases and releases for
  /// other devices don't count.
  @Test func theNewestBuildComesFirst() throws {
    let found = try Self.all(
      Self.listed("v0.23", notes: "<!-- build 23 -->"), Self.listed("v1.0-build.9"), Self.listed("v0.25", notes: "<!-- build 25 -->"),
      Self.listed("v0.23.1", notes: "Says <!-- build 99 --> first\n<!-- build 24 -->"), Self.listed("v0.40", notes: "<!-- build 40 -->", draft: true),
      Self.listed("v0.41", notes: "<!-- build 41 -->", prerelease: true), Self.listed("v0.26", ["Swirl.apk"], notes: "<!-- build 26 -->"))
    #expect(found.map(\.build) == [25, 24, 23, 9])
    #expect(found.filter { $0.isNewer(than: "0.23", build: 23) }.map(\.version) == ["0.25", "0.23.1"])
    #expect(try Self.all(Self.listed("v0.26", ["Swirl.apk"]), file: ".ipa").isEmpty)
  }

  /// GitHub's answer is a stranger's: what isn't a list of releases is refused, and so is one that's too large.
  @Test func damagedListsAreRefused() throws {
    for text in ["", "{}", "[{\"tag_name\": 5}]", "[", "null", String(repeating: "[", count: 10_000)] {
      #expect(throws: (any Error).self) { try SwirlRelease.all(from: Data(text.utf8), file: ".dmg") }
    }
    #expect(throws: (any Error).self) { try SwirlRelease.all(from: Data(count: SwirlRelease.listLimit + 1), file: ".dmg") }
    #expect(try SwirlRelease.all(from: Data("[]".utf8), file: ".dmg").isEmpty)
    let odd = try Self.all(Self.listed("v" + String(repeating: "1.", count: 40) + "1"), Self.listed("v0.\(Int.max)"), Self.listed("v0.-3"))
    #expect(odd.isEmpty)
  }

  /// How to install it, the build and who wrote it are left out, and wrapped lines belong together.
  @Test func theNotesSayWhatsNew() throws {
    let notes = "Nothing gets lost\n\nUploads carry on\nafter a crash.\n\n- **Links:** they ask\n  first.\n- Files\n\nCo-Authored-By: X <x@example.org>\n\n---\n| Mac | Swirl.dmg |\n\n<!-- build 24 -->\n"
    let changes = try #require(try Self.all(Self.listed("v0.24", notes: notes)).first).changes
    #expect(changes == [
      .init(kind: .title, text: "Nothing gets lost"), .init(kind: .text, text: "Uploads carry on after a crash."),
      .init(kind: .point, text: "**Links:** they ask first."), .init(kind: .point, text: "Files"),
    ])
  }
}

/// The Mac's updates come from Sparkle, which offers only a higher `sparkle:version` than the app's own build and refuses to install
/// one whose bundle has a lower build. These check that nothing in the project turns that off, and that every update is checked
/// against Swirl's key before Sparkle even unpacks it.
@Suite("Updates on the Mac")
struct SparkleSettingsTests {
  static let root: URL? = {
    var root = URL(filePath: #filePath)
    for _ in 0..<5 { root.deleteLastPathComponent() }
    return FileManager.default.fileExists(atPath: root.appending(path: "Docs/ARCHITECTURE.md").path) ? root : nil
  }()

  @Test(.enabled(if: SparkleSettingsTests.root != nil)) func sparkleOnlyTakesSignedNewerUpdates() throws {
    let root = try #require(Self.root)
    let data = try Data(contentsOf: root.appending(path: "App/Info.plist"))
    let info = try #require(try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
    #expect(info["SUPublicEDKey"] as? String == "$(UPDATE_PUBLIC_KEY)")
    #expect(info["SUVerifyUpdateBeforeExtraction"] as? Bool == true)
    #expect(info["SUAllowsPackageUpdates"] as? Bool == false)
    #expect((info["SUFeedURL"] as? String)?.hasPrefix("https://github.com/") == true)
    let project = try String(contentsOf: root.appending(path: "Swirl.xcodeproj/project.xcproj"), encoding: .utf8)
    let key = try #require(project.firstMatch(of: /"UPDATE_PUBLIC_KEY": "([A-Za-z0-9+\/=]*)"/)?.1)
    #expect(Data(base64Encoded: String(key))?.count == 32, "Sparkle's public key has to be an Ed25519 key")
    // A comparator of Swirl's own, or the downgrade switch, could let an older build in.
    for name in try FileManager.default.contentsOfDirectory(atPath: root.appending(path: "App/Integration/Updates").path) where name.hasSuffix(".swift") {
      let code = try String(contentsOf: root.appending(path: "App/Integration/Updates/\(name)"), encoding: .utf8)
      #expect(!code.contains("versionComparator"), "\(name)")
      #expect(!code.contains("SPARKLE_AUTOMATED_DOWNGRADES"), "\(name)")
    }
    // The feed says which build each update is, and the script refuses a feed that doesn't.
    let feed = try String(contentsOf: root.appending(path: "Scripts/sign-feed.sh"), encoding: .utf8)
    #expect(feed.contains("<sparkle:version>$number</sparkle:version>"))
  }
}
