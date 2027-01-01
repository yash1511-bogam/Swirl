import SwiftUI
import TorrentEngine
import UniformTypeIdentifiers

/// Lists of feeds as feed readers write them. No system type has them, so it's known by its ending.
private let opmlType = UTType(filenameExtension: "opml", conformingTo: .xml) ?? .xml

/// Every feed as OPML, made only when it's shared. Logins aren't in it.
struct FeedListFile: Transferable {
  let make: @Sendable () async -> Data

  static var transferRepresentation: some TransferRepresentation {
    DataRepresentation(exportedContentType: opmlType) { file in await file.make() }
      .suggestedFileName("Swirl Feeds.opml")
  }
}

/// Rules as a file that Swirl reads on any device, with the addresses of the feeds they read.
struct FeedRulesFile: Transferable {
  let make: @Sendable () async -> Data

  static var transferRepresentation: some TransferRepresentation {
    DataRepresentation(exportedContentType: .json) { file in await file.make() }
      .suggestedFileName("Swirl Feed Rules.json")
  }
}

/// Moving feeds and rules in and out: from the Files app, and to the share sheet, which also saves them in Files.
struct FeedFileItems: View {
  @Environment(FeedStore.self) private var feeds
  @Binding var isImporting: Bool

  var body: some View {
    let store = feeds
    // The file says which it is, so both are taken in the same way.
    Button("Import Feeds…", systemImage: "square.and.arrow.down") { isImporting = true }
      .disabled(!feeds.canChange)
    Button("Import Rules…", systemImage: "square.and.arrow.down") { isImporting = true }
      .disabled(!feeds.canChange)
    ShareLink(
      item: FeedListFile { await store.exportOPML() },
      preview: SharePreview(String(localized: "Swirl Feeds"), image: Image(systemName: "dot.radiowaves.up.forward"))
    ) {
      Label("Export Feeds…", systemImage: "square.and.arrow.up")
    }
    .disabled(feeds.feeds.isEmpty)
    ShareLink(item: FeedRulesFile { await store.exportRules() }, preview: SharePreview(String(localized: "Swirl Feed Rules"), image: Image(systemName: "bolt"))) {
      Label("Export Rules…", systemImage: "square.and.arrow.up")
    }
    .disabled(feeds.rules.rules.isEmpty)
  }
}

/// The Feeds tab's own menu: the rules, the history, and moving feeds and rules in and out.
struct FeedsMenu: View {
  @Environment(Navigator.self) private var navigator
  @Binding var isImporting: Bool

  var body: some View {
    Menu("More", systemImage: "ellipsis") {
      Button("Feed Rules", systemImage: "bolt") { navigator.feeds = [.rules] }
      Button("History", systemImage: "clock.arrow.circlepath") { navigator.feeds = [.history(.everything)] }
      Divider()
      FeedFileItems(isImporting: $isImporting)
    }
  }
}

extension View {
  /// Takes in feeds from an OPML file, or rules from Swirl's own files or qBittorrent's, chosen in the Files app.
  func feedFileImporter(isPresented: Binding<Bool>) -> some View { modifier(FeedFileImporter(isPresented: isPresented)) }
}

private struct FeedFileImporter: ViewModifier {
  @Environment(FeedStore.self) private var feeds
  @Environment(Navigator.self) private var navigator
  @Binding var isPresented: Bool
  @State private var problem: String?
  @State private var problemTitle = String(localized: "Couldn’t Import the File")

  /// More than any list of feeds or rules needs. The readers have the same limit.
  private nonisolated static let largest = 8 << 20

  func body(content: Content) -> some View {
    content
      .fileImporter(isPresented: $isPresented, allowedContentTypes: [opmlType, .xml, .json, .plainText]) { result in
        switch result {
        case .success(let url): Task { await take(url) }
        case .failure(let error):
          Haptics.play(.failure)
          problemTitle = String(localized: "Couldn’t Import the File")
          problem = error.localizedDescription
        }
      }
      .alert(problemTitle, isPresented: Binding(get: { problem != nil }, set: { if !$0 { problem = nil } })) {
        Button("OK") { problem = nil }
      } message: {
        Text(problem ?? "")
      }
  }

  private func take(_ url: URL) async {
    let read = await Task.detached(priority: .userInitiated) { Self.read(url) }.value
    let data: Data
    do {
      data = try read.get()
    } catch {
      return fail(String(localized: "Couldn’t Import the File"), error)
    }
    let isFeedList = Self.isMarkup(data)
    do {
      let result = try isFeedList ? feeds.importOPML(data) : feeds.importRules(data)
      say(result)
    } catch {
      fail(isFeedList ? String(localized: "Couldn’t Import the Feeds") : String(localized: "Couldn’t Import the Rules"), error)
    }
  }

  private func fail(_ title: String, _ error: any Error) {
    Haptics.play(.failure)
    problemTitle = title
    problem = error.localizedDescription
  }

  private func say(_ result: FeedImport) {
    var parts: [String] = []
    if result.feeds > 0 { parts.append(String(localized: "New feeds: \(result.feeds)")) }
    if result.rules > 0 { parts.append(String(localized: "New rules: \(result.rules)")) }
    if result.skipped > 0 { parts.append(String(localized: "Left out: \(result.skipped)")) }
    let isNew = result.feeds + result.rules > 0
    Haptics.play(isNew ? .success : .warning)
    navigator.say(parts.isEmpty ? String(localized: "Everything in the file is here already.") : parts.joined(separator: " · "), symbol: "square.and.arrow.down")
  }

  /// Reads a file the person chose, which can be anything, with its size checked first.
  private nonisolated static func read(_ url: URL) -> Result<Data, any Error> {
    let isScoped = url.startAccessingSecurityScopedResource()
    defer { if isScoped { url.stopAccessingSecurityScopedResource() } }
    do {
      let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
      guard size <= largest else { throw FeedFileProblem.tooLarge }
      let data = try Data(contentsOf: url, options: .mappedIfSafe)
      guard data.count <= largest else { throw FeedFileProblem.tooLarge }
      return .success(data)
    } catch {
      return .failure(error)
    }
  }

  /// OPML is XML and rules are JSON, so the first character that isn't a space says which.
  private nonisolated static func isMarkup(_ data: Data) -> Bool {
    let start = data.prefix(4_096)
    // UTF-16 is only used for XML here.
    if start.starts(with: [0xFF, 0xFE]) || start.starts(with: [0xFE, 0xFF]) { return true }
    let text = start.starts(with: [0xEF, 0xBB, 0xBF]) ? start.dropFirst(3) : start
    return text.first { ![0x20, 0x09, 0x0A, 0x0D].contains($0) } == UInt8(ascii: "<")
  }
}

private enum FeedFileProblem: LocalizedError {
  case tooLarge

  var errorDescription: String? { String(localized: "This file is too large to be a list of feeds or rules.") }
}
