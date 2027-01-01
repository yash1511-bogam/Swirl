import Foundation
// The iPhone app gets the release from the engine. Scripts/test-ios-ci.sh compiles the engine's file next to this one instead.
#if canImport(TorrentEngine)
import TorrentEngine
#endif

/// How a newer version reaches an iPhone or iPad. iOS lets no app replace itself, so Swirl hands the release's file to the app that
/// installed it, AltStore or SideStore, which signs it again and installs it, and otherwise opens the release's page.
///
/// iOS doesn't let Swirl look inside the file before that app installs it, and AltStore installs an older build as readily as a
/// newer one. So this is where an older or the same version is stopped: only a release with a higher build than this one is
/// handed over, whatever a list or a button asks for.
enum UpdateHandOver {
  /// Apps that put others on an iPhone, and do the same with their new versions.
  enum Helper: String, CaseIterable, Sendable {
    case altStore = "altstore", sideStore = "sidestore"

    var name: String {
      switch self {
      case .altStore: "AltStore"
      case .sideStore: "SideStore"
      }
    }

    /// The link that asks it to install a file. Only a file that comes encrypted is handed over, so nobody on the way can swap it.
    func installs(_ file: URL) -> URL? {
      guard file.scheme?.lowercased() == "https", file.host() != nil else { return nil }
      var link = URLComponents()
      link.scheme = rawValue
      link.host = "install"
      link.queryItems = [URLQueryItem(name: "url", value: file.absoluteString)]
      return link.url
    }
  }

  enum Way: Equatable, Sendable {
    /// Into the helper, which installs it.
    case helper(URL)
    /// To the release's page, to get it by hand.
    case page(URL)
  }

  /// Where someone who asks for this release is sent, or nil when it isn't newer than the version that runs.
  static func way(to release: SwirlRelease, installed version: String, build: Int, helper: Helper?) -> Way? {
    guard release.isNewer(than: version, build: build) else { return nil }
    if let link = helper?.installs(release.download) { return .helper(link) }
    return .page(release.page)
  }
}
