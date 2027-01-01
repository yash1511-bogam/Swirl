import Foundation

/// One blocklist the person chose: from an address on the web, which is loaded again when it's due, or a file they imported,
/// which Swirl keeps a copy of (`TorrentSession.importBlocklist`).
public struct BlocklistSource: Sendable, Codable, Hashable, Identifiable {
  public var id: UUID
  public var name: String
  /// Where it's loaded from, through the route (`.web`). Nil for an imported file.
  public var url: URL?
  public var isEnabled: Bool

  public init(id: UUID = UUID(), name: String, url: URL? = nil, isEnabled: Bool = true) {
    self.id = id
    self.name = name
    self.url = url
    self.isEnabled = isEnabled
  }

  public var isImported: Bool { url == nil }

  private enum CodingKeys: String, CodingKey { case id, name, url, isEnabled }

  /// What can't be read keeps its usual value, so that settings of other versions still open.
  public init(from decoder: any Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    id = try c.decode(UUID.self, forKey: .id)
    name = (try? c.decodeIfPresent(String.self, forKey: .name)) ?? ""
    url = try? c.decodeIfPresent(URL.self, forKey: .url)
    isEnabled = (try? c.decodeIfPresent(Bool.self, forKey: .isEnabled)) ?? true
  }
}

/// Blocklists and lasting bans: which lists apply, how often those from the web are loaded again, whether trackers and
/// web seeds are checked too, and whether clients that only take are banned by what they do.
///
/// Lists keep away addresses that someone collected. They don't make anyone anonymous or invisible: whoever watches a swarm
/// does it from addresses that no list knows.
public struct BlocklistSettings: Sendable, Codable, Hashable {
  public var lists: [BlocklistSource]
  /// Hours between two loads of a list from the web, one of `updateChoices`. 0 loads them only when the person asks.
  public var updateHours: Int
  /// Trackers and web seeds on a list aren't asked either, not only peers and DHT nodes.
  public var appliesToServers: Bool
  /// Bans peers by what they do, not by the name they give, which anyone can fake: those that take a lot from a transfer and
  /// give nothing back of what it needs, and those that lie about what they have.
  public var bansTakers: Bool

  public static let updateChoices = [0, 6, 12, 24, 72, 168]
  public static let standardUpdateHours = 24
  /// More lists than anyone needs.
  public static let largestLists = 16

  public init(lists: [BlocklistSource] = [], updateHours: Int = standardUpdateHours, appliesToServers: Bool = false, bansTakers: Bool = false) {
    self.lists = lists
    self.updateHours = updateHours
    self.appliesToServers = appliesToServers
    self.bansTakers = bansTakers
  }

  private enum CodingKeys: String, CodingKey { case lists, updateHours, appliesToServers, bansTakers }

  /// What can't be read keeps its usual value, so that settings of other versions still open.
  public init(from decoder: any Decoder) throws {
    let usual = BlocklistSettings()
    guard let c = try? decoder.container(keyedBy: CodingKeys.self) else {
      self = usual
      return
    }
    lists = (try? c.decodeIfPresent([BlocklistSource].self, forKey: .lists)) ?? usual.lists
    updateHours = (try? c.decodeIfPresent(Int.self, forKey: .updateHours)) ?? usual.updateHours
    appliesToServers = (try? c.decodeIfPresent(Bool.self, forKey: .appliesToServers)) ?? usual.appliesToServers
    bansTakers = (try? c.decodeIfPresent(Bool.self, forKey: .bansTakers)) ?? usual.bansTakers
  }

  /// The lists that apply.
  public var enabledLists: [BlocklistSource] { lists.filter(\.isEnabled) }

  /// The same, with values that can be used: an interval of the choices, at most `largestLists` lists with IDs of their own,
  /// names that fit in a line, and only addresses on the web over HTTP or HTTPS.
  public var tidied: BlocklistSettings {
    var settings = self
    settings.updateHours = Self.updateChoices.contains(updateHours) ? updateHours : Self.standardUpdateHours
    var seen = Set<UUID>()
    settings.lists = lists.filter { seen.insert($0.id).inserted }.prefix(Self.largestLists).map { list in
      var list = list
      list.name = String(list.name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(100))
      if let url = list.url, !Self.isLoadable(url) { list.isEnabled = false }
      if list.name.isEmpty { list.name = list.url?.host ?? String(localized: "Blocklist") }
      return list
    }
    return settings
  }

  /// An address a list can be loaded from: HTTP or HTTPS, with a server.
  public static func isLoadable(_ url: URL) -> Bool {
    guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https", let host = url.host, !host.isEmpty else { return false }
    return url.absoluteString.utf8.count <= 2048
  }
}

/// What the blocklists do now, for the Privacy pages: see `AddressFilter`.
public struct BlocklistStatus: Sendable, Hashable {
  public struct List: Sendable, Hashable, Identifiable {
    public var id: UUID
    /// Entries in the version in use, and when that was loaded or found to be the latest. Nil before the first one.
    public var entries: Int?
    public var updated: Date?
    /// Lines of that version that couldn't be read, or were left out because they were far too broad.
    public var skipped = 0
    public var isUpdating = false
    /// Why the last try didn't work, in words people can read. The version before it stays in use.
    public var problem: String?
    /// When it's loaded again by itself. Nil for an imported list, and while lists are only loaded by hand.
    public var nextUpdate: Date?

    public init(id: UUID) { self.id = id }
  }

  public var lists: [List] = []
  /// The ranges of addresses that are kept away, after the lists were merged.
  public var ipv4Ranges = 0
  public var ipv6Ranges = 0
  /// While the lists are made ready, peers wait: nothing goes to an address before it's clear that it's not on a list.
  public var isPreparing = false
  /// Bans that hold now.
  public var bans = 0
  /// Changes whenever a ban comes, goes or ends, so that a list of them knows when to ask again.
  public var bansRevision = 0
  /// Lists that are due wait for a network that isn't mobile data.
  public var waitsForWiFi = false

  public init() {}

  public func list(_ id: UUID) -> List? { lists.first { $0.id == id } }
}
