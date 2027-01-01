import XCTest
// The app gets the release from the engine. Scripts/test-ios-ci.sh compiles the engine's file into the app's module instead.
#if canImport(TorrentEngine)
import TorrentEngine
#endif
@testable import Swirl

final class ReleaseTests: XCTestCase {
  private func release(_ tag: String, _ files: String..., isDraft: Bool = false, notes: String? = nil) -> String {
    let assets = files.map { #"{"name":"\#($0)","browser_download_url":"https://example.org/\#(tag)/\#($0)"}"# }.joined(separator: ",")
    return #"{"tag_name":"\#(tag)","body":\#(notes.map { "\"\($0)\"" } ?? "null"),"html_url":"https://example.org/\#(tag)","draft":\#(isDraft),"prerelease":false,"assets":[\#(assets)]}"#
  }

  private func newest(_ releases: String..., file: String) throws -> SwirlRelease? {
    try SwirlRelease.newest(from: Data("[\(releases.joined(separator: ","))]".utf8), file: file)
  }

  /// A release for one kind of device isn't an update for the others.
  func testOnlyReleasesWithAnAppForThisDeviceCount() throws {
    let all = [release("v0.31", "Swirl.dmg"), release("v0.30", "Swirl.dmg", "Swirl.ipa", "Swirl.ipa.sha256"), release("v0.40", "Swirl.ipa", isDraft: true)]
    let phone = try XCTUnwrap(newest(all[0], all[1], all[2], file: ".ipa"))
    XCTAssertEqual(phone.version, "0.30")
    XCTAssertEqual(phone.download.absoluteString, "https://example.org/v0.30/Swirl.ipa")
    XCTAssertEqual(phone.page.absoluteString, "https://example.org/v0.30")
    XCTAssertEqual(try newest(all[0], all[1], file: ".dmg")?.version, "0.31")
    XCTAssertNil(try newest(all[0], file: ".ipa"))
  }

  /// The version went from 1.0 down to 0.17, so the build decides.
  func testTheBuildDecides() throws {
    let old = release("v1.0-build.9", "Swirl.dmg"), new = release("v0.21", "Swirl.dmg")
    let release = try XCTUnwrap(newest(old, new, file: ".dmg"))
    XCTAssertEqual(release.version, "0.21")
    XCTAssertTrue(release.isNewer(than: "0.20", build: 20))
    XCTAssertTrue(release.isNewer(than: "1.0", build: 9))
    XCTAssertFalse(release.isNewer(than: "0.21", build: 21))
  }

  func testAVersionInBetweenIsNewerThanTheOneBefore() throws {
    let all = ["v1.0-build.16", "v0.20", "v0.21.001", "v0.21"].map { release($0, "Swirl.ipa") }
    let between = try XCTUnwrap(newest(all[0], all[1], all[2], all[3], file: ".ipa"))
    XCTAssertEqual(between.version, "0.21.001")
    XCTAssertTrue(between.isNewer(than: "0.21", build: 21))
    XCTAssertFalse(between.isNewer(than: "0.21.001", build: 22))
    let next = try XCTUnwrap(newest(all[2], release("v0.23", "Swirl.ipa"), file: ".ipa"))
    XCTAssertEqual(next.version, "0.23")
    XCTAssertTrue(next.isNewer(than: "0.21.001", build: 22))
  }

  /// Whatever a version is called, its build says whether it's newer.
  func testTheNotesSayWhichBuildItIs() throws {
    let old = release("v0.21.001", "Swirl.ipa")
    let new = release("v0.21.002", "Swirl.ipa", notes: #"Says <!-- build 99 --> itself\n\n<!-- build 24 -->\n"#)
    let release = try XCTUnwrap(newest(old, new, file: ".ipa"))
    XCTAssertEqual(release.version, "0.21.002")
    XCTAssertEqual(release.build, 24)
    XCTAssertTrue(release.isNewer(than: "0.21.001", build: 22))
    XCTAssertTrue(release.isNewer(than: "0.23", build: 23))
    XCTAssertFalse(release.isNewer(than: "0.21.002", build: 24))
    XCTAssertFalse(release.isNewer(than: "0.25", build: 25))
  }

  /// How to install it, the build and who wrote it are left out, and wrapped lines belong together.
  func testTheNotesSayWhatsNew() throws {
    let notes = #"Nothing gets lost\n\nUploads carry on\nafter a crash.\n\n- **Links:** they ask\n  first.\n- Files\n\nCo-Authored-By: X <x@example.org>\n\n---\n| Mac | Swirl.dmg |\n\n<!-- build 24 -->\n"#
    let changes = try XCTUnwrap(newest(release("v0.24", "Swirl.ipa", notes: notes), file: ".ipa")).changes
    XCTAssertEqual(changes, [
      .init(kind: .title, text: "Nothing gets lost"), .init(kind: .text, text: "Uploads carry on after a crash."),
      .init(kind: .point, text: "**Links:** they ask first."), .init(kind: .point, text: "Files"),
    ])
    XCTAssertEqual(try newest(release("v0.24", "Swirl.ipa"), file: ".ipa")?.changes, [])
  }

  func testEveryNewerVersionIsListedTheNewestFirst() throws {
    let list = [release("v0.23", "Swirl.ipa", notes: "<!-- build 23 -->"), release("v0.25", "Swirl.ipa", notes: "<!-- build 25 -->"), release("v0.23.1", "Swirl.ipa", notes: "<!-- build 24 -->")]
    let all = try SwirlRelease.all(from: Data("[\(list.joined(separator: ","))]".utf8), file: ".ipa")
    XCTAssertEqual(all.map(\.version), ["0.25", "0.23.1", "0.23"])
    XCTAssertEqual(all.filter { $0.isNewer(than: "0.23", build: 23) }.count, 2)
  }

  func testMajorMinorAndPatchVersionsAreFound() throws {
    for version in ["1.0.0", "1.0", "2.1.3", "0.24", "0.23.1", "0.23.001", "0.21.002"] {
      let old = release("v0.23", "Swirl.ipa", notes: "<!-- build 23 -->"), new = release("v" + version, "Swirl.ipa", notes: "<!-- build 24 -->")
      for found in [try newest(old, new, file: ".ipa"), try newest(new, old, file: ".ipa")] {
        let release = try XCTUnwrap(found)
        XCTAssertEqual(release.version, version)
        XCTAssertTrue(release.isNewer(than: "0.23", build: 23), version)
        XCTAssertFalse(release.isNewer(than: version, build: 24), version)
      }
    }
  }
}
