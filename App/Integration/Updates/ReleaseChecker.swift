import Foundation

/// A published version of Swirl.
struct AppRelease: Equatable, Sendable {
  var version: String
  /// What tells which of two is newer, or 0 for a release made by hand, which only has a version.
  var build: Int
  /// The app itself, for this kind of device.
  var download: URL
  /// Where the release is described.
  var page: URL

  /// Reads a tag such as "v0.17", whose second part is the build number, or "v0.21.001", which came after 0.21. Up to build 16
  /// they were like "v1.0-build.16".
  init?(tag: String, download: URL, page: URL) {
    guard let match = tag.wholeMatch(of: /v?(\d+(?:\.\d+)*)(?:-build\.(\d+))?/) else { return nil }
    version = String(match.1)
    let parts = version.split(separator: ".")
    build = match.2.flatMap { Int($0) } ?? (parts.count > 1 && parts[0] == "0" ? Int(parts[1]) ?? 0 : 0)
    self.download = download
    self.page = page
  }

  /// The build number decides, because the version went from 1.0 down to 0.17. Only 0.21 and 0.21.001 have the same here.
  func isNewer(than version: String, build: Int) -> Bool {
    if self.build > 0, build > 0, self.build != build { return self.build > build }
    return self.version.compare(version, options: .numeric) == .orderedDescending
  }
}

/// Finds Swirl's newest release on GitHub.
enum ReleaseChecker {
  private struct Release: Decodable {
    struct Asset: Decodable {
      var name: String
      var browser_download_url: URL
    }
    var tag_name: String
    var html_url: URL
    var draft: Bool
    var prerelease: Bool
    var assets: [Asset]
  }

  /// - Parameter file: How the app's file ends: only releases that have one count.
  static func newest(in repository: String, file: String) async throws -> AppRelease {
    guard let url = URL(string: "https://api.github.com/repos/\(repository)/releases?per_page=20") else { throw URLError(.badURL) }
    var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
    request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
    let (data, response) = try await URLSession.shared.data(for: request)
    guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
    guard let newest = try newest(from: data, file: file) else { throw URLError(.cannotParseResponse) }
    return newest
  }

  static func newest(from data: Data, file: String) throws -> AppRelease? {
    try JSONDecoder().decode([Release].self, from: data)
      .filter { !$0.draft && !$0.prerelease }
      .compactMap { release in
        guard let app = release.assets.first(where: { $0.name.hasSuffix(file) }) else { return nil }
        return AppRelease(tag: release.tag_name, download: app.browser_download_url, page: release.html_url)
      }
      .max { $1.isNewer(than: $0.version, build: $0.build) }
  }
}
