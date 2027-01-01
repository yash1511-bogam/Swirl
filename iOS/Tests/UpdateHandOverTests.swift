import XCTest
// The app gets the release from the engine. Scripts/test-ios-ci.sh compiles the engine's file into the app's module instead.
#if canImport(TorrentEngine)
import TorrentEngine
#endif
@testable import Swirl

/// Only a newer build is ever handed to AltStore or SideStore, which would install an older one as readily.
final class UpdateHandOverTests: XCTestCase {
  private func release(_ tag: String, build: Int, file: String = "https://github.com/owner/Swirl/releases/download/v0.30/Swirl-0.30-ios.ipa") throws -> SwirlRelease {
    try XCTUnwrap(SwirlRelease(tag: tag, notes: "What's new\n\n<!-- build \(build) -->", download: XCTUnwrap(URL(string: file)), page: XCTUnwrap(URL(string: "https://github.com/owner/Swirl/releases/tag/\(tag)"))))
  }

  func testANewerBuildGoesToTheHelper() throws {
    let new = try release("v0.30", build: 30)
    guard case .helper(let link)? = UpdateHandOver.way(to: new, installed: "0.29", build: 29, helper: .altStore) else { return XCTFail("Not handed over") }
    let parts = try XCTUnwrap(URLComponents(url: link, resolvingAgainstBaseURL: false))
    XCTAssertEqual(parts.scheme, "altstore")
    XCTAssertEqual(parts.host, "install")
    XCTAssertEqual(parts.queryItems?.first { $0.name == "url" }?.value, new.download.absoluteString)
    XCTAssertEqual(UpdateHandOver.way(to: new, installed: "0.29", build: 29, helper: nil), .page(new.page))
    guard case .helper(let other)? = UpdateHandOver.way(to: new, installed: "0.29", build: 29, helper: .sideStore) else { return XCTFail("Not handed over") }
    XCTAssertEqual(other.scheme, "sidestore")
  }

  /// Whatever the version says, the same build or an older one is never installed over this one.
  func testTheSameOrAnOlderBuildIsNeverHandedOver() throws {
    for helper in [UpdateHandOver.Helper.altStore, .sideStore, nil] {
      XCTAssertNil(UpdateHandOver.way(to: try release("v0.30", build: 30), installed: "0.30", build: 30, helper: helper))
      XCTAssertNil(UpdateHandOver.way(to: try release("v0.29", build: 29), installed: "0.30", build: 30, helper: helper))
      // A higher version with a lower build is older: the version went from 1.0 down to 0.17.
      XCTAssertNil(UpdateHandOver.way(to: try release("v1.0", build: 9), installed: "0.30", build: 30, helper: helper))
      XCTAssertNil(UpdateHandOver.way(to: try release("v0.30", build: 30), installed: "0.31", build: 30, helper: helper))
    }
  }

  /// A release without a build can't be shown to be newer, so it isn't one.
  func testAReleaseWithoutABuildIsLeftOut() throws {
    let file = try XCTUnwrap(URL(string: "https://example.org/Swirl.ipa"))
    XCTAssertNil(SwirlRelease(tag: "v1.5", download: file, page: file))
    XCTAssertNil(SwirlRelease(tag: "v0.30", notes: "<!-- build 0 -->", download: file, page: file))
    XCTAssertNil(SwirlRelease(tag: "nightly", notes: "<!-- build 40 -->", download: file, page: file))
  }

  /// A file that doesn't come encrypted could be swapped on the way, so its page opens instead.
  func testOnlyAnEncryptedFileIsHandedOver() throws {
    let plain = try release("v0.30", build: 30, file: "http://github.com/owner/Swirl/releases/download/v0.30/Swirl.ipa")
    XCTAssertEqual(UpdateHandOver.way(to: plain, installed: "0.29", build: 29, helper: .altStore), .page(plain.page))
    XCTAssertNil(UpdateHandOver.Helper.altStore.installs(try XCTUnwrap(URL(string: "file:///var/mobile/Swirl.ipa"))))
  }
}
