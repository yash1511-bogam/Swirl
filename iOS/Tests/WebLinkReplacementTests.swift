import CloudStorage
import DownloadKit
import Foundation
import XCTest
@testable import Swirl

/// What goes along with a new address for a web download: a sign-in only to its own site, and which cloud services the card
/// for links offers to let load a file themselves.
final class WebLinkReplacementTests: XCTestCase {
  private let old = URL(string: "https://files.example/film.mkv?token=1")!
  private let saved = DownloadSignIn(user: "ann", password: "secret", cookies: "session=1")

  func testASignInStaysWithItsOwnSite() {
    let same = URL(string: "https://files.example/film.mkv?token=2")!
    XCTAssertEqual(WebDownloadStore.signIn(for: same, from: old, had: saved, embedded: nil), saved)
    // Another host, port or scheme gets nothing of it.
    for other in ["https://cdn.example/film.mkv", "https://files.example:8443/film.mkv", "http://files.example/film.mkv"] {
      XCTAssertNil(WebDownloadStore.signIn(for: URL(string: other)!, from: old, had: saved, embedded: nil), other)
    }
  }

  func testANameAndPasswordInTheNewAddressTakeThePlaceOfTheOldOnes() {
    let embedded = DownloadSignIn(user: "bob", password: "other")
    let same = WebDownloadStore.signIn(for: URL(string: "https://files.example/b")!, from: old, had: saved, embedded: embedded)
    XCTAssertEqual(same, DownloadSignIn(user: "bob", password: "other", cookies: "session=1"))
    // On another site only what was written into its address goes.
    XCTAssertEqual(WebDownloadStore.signIn(for: URL(string: "https://cdn.example/b")!, from: old, had: saved, embedded: embedded), embedded)
    XCTAssertNil(WebDownloadStore.signIn(for: URL(string: "https://cdn.example/b")!, from: old, had: nil, embedded: nil))
  }

  func testASiteIsItsSchemeHostAndPort() {
    XCTAssertTrue(WebDownloadStore.isSameSite(URL(string: "https://Files.Example/a")!, URL(string: "https://files.example:443/b")!))
    XCTAssertFalse(WebDownloadStore.isSameSite(URL(string: "https://files.example/a")!, URL(string: "https://files.example.evil/a")!))
    XCTAssertFalse(WebDownloadStore.isSameSite(URL(string: "file:///a")!, URL(string: "file:///a")!))
  }

  func testOnlyServicesThatFetchByThemselvesAreOffered() {
    XCTAssertTrue(CloudDownloadPlaces.fetchesByItself(.azure))
    for provider in CloudProvider.allCases where provider != .azure {
      XCTAssertFalse(CloudDownloadPlaces.fetchesByItself(provider), provider.rawValue)
    }
    XCTAssertFalse(CloudDownloadPlaces.fetchesByItself(nil))
  }
}
