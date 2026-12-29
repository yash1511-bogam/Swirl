import XCTest
@testable import Swirl

final class ReleaseTests: XCTestCase {
  private func release(_ tag: String, _ files: String..., isDraft: Bool = false) -> String {
    let assets = files.map { #"{"name":"\#($0)","browser_download_url":"https://example.org/\#(tag)/\#($0)"}"# }.joined(separator: ",")
    return #"{"tag_name":"\#(tag)","html_url":"https://example.org/\#(tag)","draft":\#(isDraft),"prerelease":false,"assets":[\#(assets)]}"#
  }

  private func newest(_ releases: String..., file: String) throws -> AppRelease? {
    try ReleaseChecker.newest(from: Data("[\(releases.joined(separator: ","))]".utf8), file: file)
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
}
