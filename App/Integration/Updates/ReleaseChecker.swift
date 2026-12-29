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
  /// What's new in it.
  var changes: [Change] = []

  /// A part of the notes, which can have bold words in Markdown.
  struct Change: Equatable, Sendable {
    enum Kind: Sendable { case title, text, point }
    var kind: Kind
    var text: String
  }

  /// Reads a tag such as "v0.23.001". The notes say which build it is, in a last line that isn't shown. Up to 0.21.001 they
  /// didn't, and the build was the second part of the version, or, up to build 16, like in "v1.0-build.16".
  init?(tag: String, notes: String? = nil, download: URL, page: URL) {
    guard let match = tag.wholeMatch(of: /v?(\d+(?:\.\d+)*)(?:-build\.(\d+))?/) else { return nil }
    version = String(match.1)
    let parts = version.split(separator: ".")
    // Whatever else is in the notes comes before it.
    let noted = notes?.matches(of: /<!-- build (\d+) -->/).last.flatMap { Int($0.1) }
    build = noted ?? match.2.flatMap { Int($0) } ?? (parts.count > 1 && parts[0] == "0" ? Int(parts[1]) ?? 0 : 0)
    self.download = download
    self.page = page
    changes = Self.changes(in: notes ?? "")
  }

  /// What the notes say about the version. How to install it comes after a line, and nobody who has Swirl needs that.
  static func changes(in notes: String) -> [Change] {
    var result: [Change] = [], isOpen = false
    for line in notes.replacing(/<!--.*?-->/, with: "").split(separator: "\n", omittingEmptySubsequences: false) {
      let text = line.trimmingCharacters(in: .whitespaces)
      if text == "---" { break }
      if text.isEmpty || text.hasPrefix("Co-Authored-By:") {
        isOpen = false
      } else if text.hasPrefix("- ") || text.hasPrefix("* ") {
        result.append(Change(kind: .point, text: String(text.dropFirst(2))))
        isOpen = true
      } else if isOpen {
        // The notes are wrapped, like every text in a commit.
        result[result.count - 1].text += " " + text
      } else {
        result.append(Change(kind: result.isEmpty ? .title : .text, text: text))
        isOpen = true
      }
    }
    return result
  }

  /// The build number decides, as on every system, because the version went from 1.0 down to 0.17. Only 0.21 and 0.21.001 have
  /// the same here, since they don't say which build they are.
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
    var body: String?
    var html_url: URL
    var draft: Bool
    var prerelease: Bool
    var assets: [Asset]
  }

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
    let (data, response) = try await URLSession.shared.data(for: request)
    guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
    return try all(from: data, file: file)
  }

  static func newest(from data: Data, file: String) throws -> AppRelease? { try all(from: data, file: file).first }

  static func all(from data: Data, file: String) throws -> [AppRelease] {
    try JSONDecoder().decode([Release].self, from: data)
      .filter { !$0.draft && !$0.prerelease }
      .compactMap { release in
        guard let app = release.assets.first(where: { $0.name.hasSuffix(file) }) else { return nil }
        return AppRelease(tag: release.tag_name, notes: release.body, download: app.browser_download_url, page: release.html_url)
      }
      .sorted { $0.isNewer(than: $1.version, build: $1.build) }
  }
}
