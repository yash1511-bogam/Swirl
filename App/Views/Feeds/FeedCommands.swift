import SwiftUI
import TorrentEngine
import UniformTypeIdentifiers

/// Feeds and their rules in and out through files: lists of feeds as OPML, which other feed readers read and write, and
/// Swirl's own rule files, which also read the rules qBittorrent exports. What's found or went wrong is said in the main
/// window.
@MainActor
enum FeedFiles {
  static let opml = UTType(filenameExtension: "opml", conformingTo: .xml) ?? .xml

  static func importFeeds(feeds: FeedStore, store: TorrentStore) {
    let panel = NSOpenPanel()
    panel.allowedContentTypes = [opml, .xml]
    panel.message = String(localized: "Choose a list of feeds (OPML) from Swirl or another feed reader.")
    panel.prompt = String(localized: "Import")
    guard panel.runModal() == .OK, let url = panel.url else { return }
    Task {
      do {
        let result = try feeds.importOPML(try await read(url))
        tell(store, title: String(localized: "Feeds Imported"), message: words(result))
      } catch {
        tell(store, title: String(localized: "Couldn’t Import the Feeds"), message: error.localizedDescription)
      }
    }
  }

  static func exportFeeds(feeds: FeedStore, store: TorrentStore) {
    let panel = NSSavePanel()
    panel.allowedContentTypes = [opml]
    panel.nameFieldStringValue = "\(OPML.defaultTitle).opml"
    panel.canCreateDirectories = true
    panel.message = String(localized: "Logins stay in Swirl and aren’t in the file.")
    guard panel.runModal() == .OK, let url = panel.url else { return }
    write(feeds.exportOPML(), to: url, store: store, failure: String(localized: "Couldn’t Export the Feeds"))
  }

  static func importRules(feeds: FeedStore, store: TorrentStore) {
    let panel = NSOpenPanel()
    panel.allowedContentTypes = [.json]
    panel.message = String(localized: "Choose feed rules exported from Swirl or qBittorrent.")
    panel.prompt = String(localized: "Import")
    guard panel.runModal() == .OK, let url = panel.url else { return }
    Task {
      do {
        let result = try feeds.importRules(try await read(url))
        tell(store, title: String(localized: "Rules Imported"), message: words(result))
      } catch {
        tell(store, title: String(localized: "Couldn’t Import the Rules"), message: error.localizedDescription)
      }
    }
  }

  /// Every rule, or one, with the addresses of the feeds it reads.
  static func exportRules(feeds: FeedStore, store: TorrentStore, only rule: FeedRule?) {
    let panel = NSSavePanel()
    panel.allowedContentTypes = [.json]
    panel.nameFieldStringValue = "\(fileName(rule?.name ?? String(localized: "Swirl Feed Rules"))).json"
    panel.canCreateDirectories = true
    guard panel.runModal() == .OK, let url = panel.url else { return }
    write(feeds.exportRules(rule.map { [$0.id] }), to: url, store: store, failure: String(localized: "Couldn’t Export the Rules"))
  }

  // MARK: Files

  /// A file someone chose, read away from the main thread, and only if it isn't larger than any list of feeds or rules can be.
  private nonisolated static func read(_ url: URL) async throws -> Data {
    try await Task.detached(priority: .userInitiated) {
      let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
      guard size <= 16 << 20 else { throw FeedFileProblem.tooLarge }
      let data = try Data(contentsOf: url, options: .mappedIfSafe)
      guard data.count <= 16 << 20 else { throw FeedFileProblem.tooLarge }
      return data
    }.value
  }

  /// Written as it is: the sandbox opens the chosen file only, not a temporary one next to it.
  private static func write(_ data: Data, to url: URL, store: TorrentStore, failure: String) {
    Task {
      do {
        try await Task.detached(priority: .userInitiated) { try data.write(to: url) }.value
      } catch {
        tell(store, title: failure, message: error.localizedDescription)
      }
    }
  }

  private static func tell(_ store: TorrentStore, title: String, message: String) {
    store.presentedError = PresentedError(title: title, message: message)
  }

  private static func words(_ result: FeedImport) -> String {
    var lines: [String] = []
    if result.rules > 0 { lines.append(String(localized: "New rules: \(result.rules)")) }
    lines.append(String(localized: "New feeds: \(result.feeds)"))
    if result.skipped > 0 { lines.append(String(localized: "Left out, because they were there already or Swirl can’t use them: \(result.skipped)")) }
    return lines.joined(separator: "\n")
  }

  /// A name that's safe for a file.
  private static func fileName(_ name: String) -> String {
    let cleaned = name.map { "/:\\".contains($0) || $0.isNewline ? "-" : $0 }
    let result = String(String(cleaned).trimmingCharacters(in: .whitespaces).prefix(100))
    return result.isEmpty ? String(localized: "Swirl Feed Rules") : result
  }
}

private enum FeedFileProblem: Error, LocalizedError {
  case tooLarge
  var errorDescription: String? { String(localized: "This file is too large to be a list of feeds or rules.") }
}

/// File › Import and Export of feeds and rules, and View › the parts of the Feeds view.
struct FeedCommands: Commands {
  let feeds: FeedStore
  let store: TorrentStore
  let router: WindowRouter

  var body: some Commands {
    // The server's feeds while one is shown, as the Feeds view has them.
    let feeds = store.servers?.mirror?.feeds ?? feeds
    CommandGroup(after: .importExport) {
      Button("Import Feeds…") {
        router.showMainWindow()
        FeedFiles.importFeeds(feeds: feeds, store: store)
      }
      .disabled(!feeds.canChange)
      Button("Export Feeds…") { FeedFiles.exportFeeds(feeds: feeds, store: store) }
        .disabled(feeds.feeds.isEmpty)
      Button("Import Feed Rules…") {
        router.showMainWindow()
        FeedFiles.importRules(feeds: feeds, store: store)
      }
      .disabled(!feeds.canChange)
      Button("Export Feed Rules…") { FeedFiles.exportRules(feeds: feeds, store: store, only: nil) }
        .disabled(feeds.rules.rules.isEmpty)
      Divider()
    }
    CommandGroup(after: .toolbar) {
      FeedTabCommands(store: store, router: router)
    }
  }
}

/// Feed Items, Feed Rules and Feed History, with ⌃⌘1 to ⌃⌘3. Each shows the Feeds view as well.
private struct FeedTabCommands: View {
  @AppStorage(FeedsTab.storageKey) private var tab: FeedsTab = .items
  let store: TorrentStore
  let router: WindowRouter

  var body: some View {
    ForEach(Array(FeedsTab.allCases.enumerated()), id: \.element) { index, item in
      Toggle(item.menuTitle, isOn: Binding(get: { isShowing(item) }, set: { _ in show(item) }))
        .keyboardShortcut(KeyEquivalent(Character(String(index + 1))), modifiers: [.command, .control])
    }
    Divider()
  }

  private func isShowing(_ item: FeedsTab) -> Bool {
    switch store.sidebarSelection {
    case .feeds?, .feed?: tab == item
    default: false
    }
  }

  private func show(_ item: FeedsTab) {
    router.showMainWindow()
    tab = item
    switch store.sidebarSelection {
    case .feeds?, .feed?: break
    default: store.sidebarSelection = .feeds
    }
  }
}
