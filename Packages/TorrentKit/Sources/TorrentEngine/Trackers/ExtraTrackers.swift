import Foundation
import NetworkRoute

/// Trackers on the Advanced page: extra trackers for new public transfers, from a list of one's own and one that's fetched
/// from an address every day, and whether trackers are asked for the numbers of transfers that don't run.
public struct TrackerSettings: Sendable, Codable, Hashable {
  /// Adds the extra trackers to every new public transfer, each as a tier of its own. Never to private ones (BEP 27), and to
  /// a magnet link only once its metadata says that it's public.
  public var addsExtraTrackers: Bool
  /// One's own, one address each.
  public var extraTrackers: [String]
  /// Where a list of trackers is fetched from every day, such as a text file on the web. Empty: nowhere.
  public var listAddress: String
  /// Also asks trackers for the numbers of transfers that are paused or wait in the queue (scrape), but never on mobile data
  /// or while the system saves data. Trackers learn that this device still has them, so it's off until the person turns it on.
  public var asksAboutStopped: Bool

  /// At most so many extra trackers, from the list of one's own and the fetched one together.
  public static let limit = 200

  public init(addsExtraTrackers: Bool = false, extraTrackers: [String] = [], listAddress: String = "", asksAboutStopped: Bool = false) {
    self.addsExtraTrackers = addsExtraTrackers
    self.extraTrackers = extraTrackers
    self.listAddress = listAddress
    self.asksAboutStopped = asksAboutStopped
  }

  private enum CodingKeys: String, CodingKey { case addsExtraTrackers, extraTrackers, listAddress, asksAboutStopped }

  /// What's missing is as it was before there was a choice.
  public init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    addsExtraTrackers = try container.decodeIfPresent(Bool.self, forKey: .addsExtraTrackers) ?? false
    extraTrackers = try container.decodeIfPresent([String].self, forKey: .extraTrackers) ?? []
    listAddress = try container.decodeIfPresent(String.self, forKey: .listAddress) ?? ""
    asksAboutStopped = try container.decodeIfPresent(Bool.self, forKey: .asksAboutStopped) ?? false
  }

  /// Only addresses a tracker can have, each once, at most `limit`, and the list's address without spaces.
  public var tidied: TrackerSettings {
    var copy = self
    copy.extraTrackers = Self.unique(extraTrackers.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { $0.utf8.count <= 2048 && TrackerURL.isSupported($0) })
    copy.listAddress = String(listAddress.trimmingCharacters(in: .whitespacesAndNewlines).prefix(2048))
    return copy
  }

  /// The addresses in what someone typed or pasted: one on each line, or apart by spaces or commas.
  public static func addresses(in text: String) -> [String] {
    unique(text.components(separatedBy: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ","))).filter(TrackerURL.isSupported))
  }

  /// Each tracker once, whatever login or capital letters it came with, and no more than `limit`.
  static func unique(_ addresses: [String]) -> [String] {
    var seen = Set<String>(), result: [String] = []
    for address in addresses where result.count < limit && seen.insert(TrackerURL.identity(address)).inserted { result.append(address) }
    return result
  }
}

/// The list of extra trackers fetched from `TrackerSettings.listAddress`, kept in the library so that it's there after a restart.
public struct ExtraTrackerList: Sendable, Hashable, Codable {
  /// Where it came from. A list from another address isn't used.
  public var address = ""
  public var trackers: [String] = []
  /// When it was last fetched whole.
  public var updated: Date?
  /// When fetching it was last tried, so that one that fails isn't tried every minute.
  public var tried: Date?
  /// Why the last try failed, in words for people.
  public var problem: String?

  public init() {}

  /// What's fetched at most. Real lists are a few kilobytes.
  static let sizeLimit = 256 << 10

  /// A list from the web is a stranger's: addresses one by one, only public ones a torrent file could have too, none with a
  /// login, each once, and no more than the limit.
  static func trackers(in data: Data) -> [String] {
    let text = String(decoding: data.prefix(sizeLimit), as: UTF8.self)
    var found: [String] = []
    for line in text.split(whereSeparator: \.isNewline).prefix(10_000) {
      let entry = line.trimmingCharacters(in: .whitespaces)
      guard !entry.hasPrefix("#") else { continue }
      for word in entry.split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "," }).map(String.init)
      where word.utf8.count <= 512 && TrackerURL.isPublic(word) && !TrackerURL.hasLogin(word) {
        found.append(word)
      }
    }
    return TrackerSettings.unique(found)
  }

  /// Fetches the list from its address, the way the route says for trackers, in at most 30 seconds.
  static func fetch(_ address: String, router: NetworkRouter) async -> ExtraTrackerList {
    var list = ExtraTrackerList()
    list.address = address
    list.tried = Date()
    guard let url = URL(string: address), let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme), url.host != nil else {
      list.problem = String(localized: "The list’s address has to start with http:// or https://.")
      return list
    }
    do {
      let (data, response) = try await LimitedLoader.load(url, limit: sizeLimit, timeout: 30, kind: .trackers, router: router)
      if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
        list.problem = String(localized: "The server answered with error \(http.statusCode).")
        return list
      }
      list.trackers = trackers(in: data)
      if list.trackers.isEmpty {
        list.problem = String(localized: "There are no trackers on this list.")
      } else {
        list.updated = list.tried
      }
    } catch {
      list.problem = error.localizedDescription
    }
    return list
  }
}

extension TrackerScheduler {
  /// The extra trackers for a new public transfer: one's own, then the fetched list's, if they're to be added.
  nonisolated func extraTrackers(_ settings: TrackerSettings) -> [String] {
    guard settings.addsExtraTrackers else { return [] }
    let list = extraList
    let fetched = !settings.listAddress.isEmpty && list.address == settings.listAddress ? list.trackers : []
    return TrackerSettings.unique(settings.extraTrackers.filter(TrackerURL.isSupported) + fetched)
  }
}
