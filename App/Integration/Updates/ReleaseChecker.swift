import Foundation
import NetworkRoute
import TorrentEngine

/// A published version of Swirl. Its rules are the engine's, where the package's tests check that nothing older or the same is
/// ever offered.
typealias AppRelease = SwirlRelease

/// Finds Swirl's newest release on GitHub, the way the route says for app updates: while it isn't ready, this waits for it.
enum ReleaseChecker {
  /// Twenty releases with their notes are far less, and a server that sends more is stopped there.
  static let limit = SwirlRelease.listLimit

  static func newest(in repository: String, file: String) async throws -> AppRelease {
    guard let newest = try await all(in: repository, file: file).first else { throw URLError(.cannotParseResponse) }
    return newest
  }

  /// The latest releases, the newest first.
  /// - Parameter file: How the app's file ends: only releases that have one count.
  static func all(in repository: String, file: String) async throws -> [AppRelease] {
    guard let url = URL(string: "https://api.github.com/repos/\(repository)/releases?per_page=20") else { throw URLError(.badURL) }
    var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
    request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
    let (data, _) = try await LimitedLoader.load(request, limit: limit, timeout: 60, kind: .appUpdates) { response in
      guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
    }
    return try all(from: data, file: file)
  }

  static func newest(from data: Data, file: String) throws -> AppRelease? { try SwirlRelease.newest(from: data, file: file) }

  static func all(from data: Data, file: String) throws -> [AppRelease] { try SwirlRelease.all(from: data, file: file) }
}
