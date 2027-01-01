import Foundation
import Observation
import TorrentEngine

/// Blocklists and lasting bans for the Privacy pages and the lists of peers, the same on every device. The lists are
/// settings (`AppSettings.blocklists`); what they hold and the bans are the engine's.
extension TorrentStore {
  /// Bans a peer's address for every transfer: for a day, or until it's lifted. What's open to it closes at once.
  func ban(_ address: String, forADay: Bool, in torrent: TorrentID?) {
    // A shown server's peers are banned there, by the rights it gave this device.
    if let pages = shownPages { return pages.ban(address, forADay: forADay, in: torrent) }
    // These act on this device's engine, which isn't where a shown server's peers are.
    guard remote == nil else { return }
    let session = self.session
    let name = torrent.flatMap { id in torrents.first { $0.id == id }?.name }
    let ends = forADay ? Date().addingTimeInterval(24 * 3600) : nil
    Task { await session.ban(address, until: ends, context: name) }
  }

  func liftBan(_ address: String) {
    if let pages = shownPages { return pages.liftBan(address) }
    guard remote == nil else { return }
    let session = self.session
    Task { await session.liftBan(address) }
  }

  func liftAllBans() {
    if let pages = shownPages { return pages.liftAllBans() }
    guard remote == nil else { return }
    let session = self.session
    Task { await session.liftAllBans() }
  }

  /// Loads every list from the web now, also on mobile data.
  func updateBlocklists() {
    if let pages = shownPages { return pages.updateBlocklists() }
    guard remote == nil else { return }
    let session = self.session
    Task { await session.updateBlocklists() }
  }

  /// Adds a list from the web, which is loaded at once. False if the address can't be one.
  @discardableResult
  func addBlocklist(_ text: String, name: String) -> Bool {
    let address = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let url = URL(string: address), BlocklistSettings.isLoadable(url), settings.blocklists.lists.count < BlocklistSettings.largestLists else {
      return false
    }
    let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
    settings.blocklists.lists.append(BlocklistSource(name: trimmed.isEmpty ? url.host ?? address : trimmed, url: url))
    return true
  }

  /// Takes a file as a new list. It's only added if it could be read; otherwise the problem shows like any other.
  @discardableResult
  func importBlocklist(from file: URL, name: String? = nil) async -> Bool {
    guard remote == nil, settings.blocklists.lists.count < BlocklistSettings.largestLists else { return false }
    let id = UUID()
    do {
      _ = try await session.importBlocklist(id, from: file)
      let named = name ?? file.deletingPathExtension().lastPathComponent
      settings.blocklists.lists.append(BlocklistSource(id: id, name: named))
      return true
    } catch {
      presentedError = PresentedError(title: String(localized: "Couldn’t Import the Blocklist"), message: error.localizedDescription)
      return false
    }
  }

  func removeBlocklist(_ id: UUID) { settings.blocklists.lists.removeAll { $0.id == id } }

  func setBlocklist(_ id: UUID, isEnabled: Bool) {
    guard let index = settings.blocklists.lists.firstIndex(where: { $0.id == id }) else { return }
    settings.blocklists.lists[index].isEnabled = isEnabled
  }

  #if canImport(Darwin)
  /// What the Blocklists section says about one list: how many entries, from when, or why it didn't load. Android says
  /// it in Kotlin, with dates in its own words.
  func blocklistSummary(_ source: BlocklistSource) -> String {
    let status = statistics.blocklist.list(source.id)
    if status?.isUpdating == true { return String(localized: "Loading…") }
    var parts: [String] = []
    if let entries = status?.entries, let updated = status?.updated {
      parts.append(String(localized: "Entries: \(entries)"))
      parts.append(updated.formatted(.relative(presentation: .named)))
    } else if status?.problem == nil {
      parts.append(source.isEnabled ? String(localized: "Not loaded yet") : String(localized: "Off"))
    }
    if let problem = status?.problem {
      parts.append(status?.entries == nil ? problem : String(localized: "Couldn’t load it again: \(problem)"))
    }
    return parts.joined(separator: " · ")
  }
  #endif
}

/// The bans that hold now, for the page that shows them: this device's, or those of the server that's shown, which it sends.
/// It asks again whenever a ban comes, goes or ends.
@Observable
@MainActor
final class BanList {
  private(set) var bans: [AddressBan] = []
  @ObservationIgnored private var revision: Int?
  @ObservationIgnored private var count: Int?
  /// Whose bans these are: the shown server's ID, or nil for this device's.
  @ObservationIgnored private var source: String?

  init() {}

  /// Call it whenever the store's statistics change, and when the page appears.
  func follow(_ store: TorrentStore) {
    let status = store.statistics.blocklist
    let source = store.remote?.id
    guard status.bansRevision != revision || status.bans != count || source != self.source else { return }
    revision = status.bansRevision
    count = status.bans
    self.source = source
    guard let pages = store.shownPages else {
      bans = store.session.bans()
      return
    }
    Task {
      let bans = (try? await pages.bans()) ?? []
      // Another server, or this device, may be shown by then.
      if self.source == source { self.bans = bans }
    }
  }
}

#if canImport(Darwin)
extension AddressBan {
  /// "Until you lift it", or when it ends.
  var endText: String {
    guard let ends else { return String(localized: "Until you lift it") }
    let when = ends.formatted(.relative(presentation: .named))
    return String(localized: "Ends \(when)")
  }
}
#endif
