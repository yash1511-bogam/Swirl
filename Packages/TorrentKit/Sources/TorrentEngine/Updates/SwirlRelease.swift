import Foundation

/// A published version of Swirl, as GitHub lists it, and whether it's newer than the one that runs. The Mac and iPhone apps find
/// their updates with it, where it's called `AppRelease`; Android has the same rules in `Updates.kt`.
///
/// The build number decides what's newer, on every system, because the version went from 1.0 down to 0.17. A release whose build
/// isn't known is left out, and one with the same build and version isn't newer, so nothing offers to replace a version with an
/// older one or the same one.
public struct SwirlRelease: Equatable, Sendable {
  public var version: String
  /// What tells which of two is newer, always above 0.
  public var build: Int
  /// The app itself, for this kind of device.
  public var download: URL
  /// Where the release is described.
  public var page: URL
  /// What's new in it.
  public var changes: [Change] = []

  /// A part of the notes, which can have bold words in Markdown.
  public struct Change: Equatable, Sendable {
    public enum Kind: Sendable { case title, text, point }
    public var kind: Kind
    public var text: String

    public init(kind: Kind, text: String) {
      self.kind = kind
      self.text = text
    }
  }

  /// Reads a tag such as "v0.23.001". The notes say which build it is, in a last line that isn't shown. Up to 0.21.001 they
  /// didn't, and the build was the second part of the version, or, up to build 16, like in "v1.0-build.16". Nil for a tag
  /// that's no version, or a release whose build can't be told: nothing could show that it's newer.
  public init?(tag: String, notes: String? = nil, download: URL, page: URL) {
    guard let match = tag.wholeMatch(of: /v?(\d{1,9}(?:\.\d{1,9}){0,5})(?:-build\.(\d{1,9}))?/) else { return nil }
    let version = String(match.1)
    let parts = version.split(separator: ".")
    // Whatever else is in the notes comes before it.
    let noted = notes?.matches(of: /<!-- build (\d{1,9}) -->/).last.flatMap { Int($0.1) }
    let inferred = parts.count > 1 && parts[0] == "0" ? Int(parts[1]) : nil
    guard let build = noted ?? match.2.flatMap({ Int($0) }) ?? inferred, build > 0 else { return nil }
    self.version = version
    self.build = build
    self.download = download
    self.page = page
    changes = Self.changes(in: notes ?? "")
  }

  /// What the notes say about the version. How to install it comes after a line, and nobody who has Swirl needs that.
  public static func changes(in notes: String) -> [Change] {
    var result: [Change] = [], isOpen = false
    // Any line break: GitHub keeps what was typed in its page as "\r\n", which is one Character and no "\n".
    for line in notes.replacing(/<!--.*?-->/, with: "").split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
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

  /// Whether this one may replace the version that runs. Only a higher build may: the same one or a lower one never does, whatever
  /// its version says. Only 0.21 and 0.21.001 have the same build, since they don't say which one they are, and there the version
  /// decides. A copy that was built without a number has 0, and then the version decides too.
  public func isNewer(than version: String, build: Int) -> Bool {
    if build > 0, self.build != build { return self.build > build }
    return self.version.compare(version, options: .numeric) == .orderedDescending
  }

  /// Twenty releases with their notes are far less, and `LimitedLoader` stops a server that sends more.
  public static let listLimit = 8 << 20

  private struct Listed: Decodable {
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

  /// GitHub's list of releases, the newest first. Drafts, pre-releases, those without a build and those without an app for this
  /// kind of device are left out.
  /// - Parameter file: How the app's file ends, such as ".ipa".
  public static func all(from data: Data, file: String) throws -> [SwirlRelease] {
    guard data.count <= listLimit else { throw CocoaError(.fileReadTooLarge) }
    return try JSONDecoder().decode([Listed].self, from: data)
      .filter { !$0.draft && !$0.prerelease }
      .compactMap { listed in
        guard let app = listed.assets.first(where: { $0.name.hasSuffix(file) }) else { return nil }
        return SwirlRelease(tag: listed.tag_name, notes: listed.body, download: app.browser_download_url, page: listed.html_url)
      }
      .sorted { $0.isNewer(than: $1.version, build: $1.build) }
  }

  public static func newest(from data: Data, file: String) throws -> SwirlRelease? { try all(from: data, file: file).first }
}
