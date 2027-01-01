import DownloadKit
import Foundation
import TorrentCore

/// Where a transfer's web seed came from. Private torrents only use those of their own torrent file or link.
public enum WebSeedOrigin: String, Sendable, Hashable, Codable, CaseIterable {
  case torrent, link, person
}

/// Why a web seed isn't used for a transfer anymore. It's kept with the transfer, so that a server that sent wrong data
/// isn't asked again after a restart. Turning it off and on again, or adding it again, lets it try once more.
public enum WebSeedProblem: Sendable, Hashable, Codable {
  /// Data from it failed the check (BEP 19: such an address is discarded).
  case wrongData
  /// None of the files that are still needed are there.
  case noFiles
  /// A script (BEP 17) is asked by the version 1 info hash, which a torrent of version 2 alone doesn't have.
  case needsVersion1
  /// What the server or its address did, in DownloadKit's words.
  case server(DownloadError)

  public var message: String {
    switch self {
    case .wrongData: String(localized: "It sent data that failed the check, so it isn’t used for this transfer anymore.")
    case .noFiles: String(localized: "This server doesn’t have the files of this torrent.")
    case .needsVersion1: String(localized: "This kind of web seed only works with torrents of version 1.")
    case .server(let error): error.localizedDescription
    }
  }
}

/// A web seed of a transfer, as the apps show it in the Trackers part of its details.
public struct WebSeedStatus: Sendable, Hashable, Identifiable {
  public enum State: String, Sendable, Hashable, CaseIterable {
    /// Turned off, alone or with all web seeds of the transfer.
    case off
    /// Nothing to load from it now: the transfer is complete, waits or knows its files only once its metadata is there.
    case idle
    case connecting
    case downloading
    /// After a problem that passes, or because the server is busy, until `retryDate`.
    case waiting
    /// Not used for this transfer anymore, for the reason in `message`.
    case failed

    public var label: String {
      switch self {
      case .off: String(localized: "Off")
      case .idle: String(localized: "Idle")
      case .connecting: String(localized: "Connecting")
      case .downloading: String(localized: "Downloading")
      case .waiting: String(localized: "Waiting")
      case .failed: String(localized: "Not used")
      }
    }
  }

  public var url: String
  public var kind: WebSeedAddress.Kind
  public var origin: WebSeedOrigin
  public var isEnabled: Bool
  public var state: State
  public var downloadRate: Double
  /// What arrived from it while the transfer ran this time.
  public var downloaded: Int64
  public var connections: Int
  /// Why it waits or isn't used, in words people read.
  public var message: String?
  public var retryDate: Date?

  public var id: String { kind.rawValue + " " + url }
  /// The server's name, for showing.
  public var host: String { URLComponents(string: url)?.host ?? url }
}

/// Why a web seed can't be added.
public enum WebSeedError: Error, LocalizedError, Sendable, Equatable {
  case notAnAddress
  case privateTorrent
  case tooMany

  public var errorDescription: String? {
    switch self {
    case .notAnAddress: String(localized: "That isn’t an address for a web seed. It begins with http:// or https://.")
    case .privateTorrent: String(localized: "Private torrents only use the web seeds they came with.")
    case .tooMany: String(localized: "This transfer has as many web seeds as it can have.")
    }
  }
}

/// A transfer's web seeds and what the person chose for them, kept with the transfer. It's made once from the torrent and
/// its link, and from then on it's what counts, so that removing one of the torrent's own lasts.
struct WebSeedList: Codable, Sendable, Hashable {
  struct Entry: Codable, Sendable, Hashable {
    var address: WebSeedAddress
    var origin: WebSeedOrigin
    var isEnabled: Bool
    var problem: WebSeedProblem?

    var id: String { address.kind.rawValue + " " + address.url }

    init(address: WebSeedAddress, origin: WebSeedOrigin, isEnabled: Bool, problem: WebSeedProblem?) {
      self.address = address
      self.origin = origin
      self.isEnabled = isEnabled
      self.problem = problem
    }

    /// An address or origin this version doesn't know leaves the entry out. A problem it doesn't know, such as one of a
    /// later version, lets the seed try again here, where whatever it does is checked anyway.
    init(from decoder: any Decoder) throws {
      let c = try decoder.container(keyedBy: CodingKeys.self)
      let saved = try c.decode(WebSeedAddress.self, forKey: .address)
      // Checked like an address from a torrent, as a library can come from a backup.
      guard let address = WebSeedAddress(saved.url, kind: saved.kind) else {
        throw DecodingError.dataCorruptedError(forKey: .address, in: c, debugDescription: "Not a web seed's address")
      }
      self.address = address
      origin = try c.decode(WebSeedOrigin.self, forKey: .origin)
      isEnabled = (try? c.decodeIfPresent(Bool.self, forKey: .isEnabled)) ?? true
      problem = try? c.decodeIfPresent(WebSeedProblem.self, forKey: .problem)
    }

    private enum CodingKeys: String, CodingKey { case address, origin, isEnabled, problem }
  }

  var entries: [Entry] = []
  /// The person turned web seeds off for this transfer.
  var isOff = false

  /// The torrent's own, and those of the link, and the person's at most as many again.
  static let limit = 2 * WebSeedAddress.limit

  init() {}

  /// Never throws, so that its transfer opens whatever an earlier or later version saved here.
  init(from decoder: any Decoder) throws {
    guard let c = try? decoder.container(keyedBy: CodingKeys.self) else { return }
    entries = Array(((try? c.decodeIfPresent([Lenient<Entry>].self, forKey: .entries)) ?? []).compactMap(\.value).prefix(Self.limit))
    isOff = (try? c.decodeIfPresent(Bool.self, forKey: .isOff)) ?? false
  }

  private enum CodingKeys: String, CodingKey { case entries, isOff }

  init(metainfo: Metainfo?, magnet: MagnetLink?) {
    let own = WebSeedAddress.list(metainfo?.webSeeds ?? [], kind: .files) + WebSeedAddress.list(metainfo?.httpSeeds ?? [], kind: .script)
    for address in own { add(address, origin: .torrent) }
    for address in WebSeedAddress.list(magnet?.webSeeds ?? [], kind: .files) { add(address, origin: .link) }
  }

  /// Adds it, or turns it on again and forgets its problem if it's there already. False if there's no room.
  @discardableResult
  mutating func add(_ address: WebSeedAddress, origin: WebSeedOrigin) -> Bool {
    if let index = entries.firstIndex(where: { $0.address == address }) {
      entries[index].isEnabled = true
      entries[index].problem = nil
      // The person vouches for it now, which lets it be in the same network.
      if origin == .person { entries[index].origin = .person }
      return true
    }
    guard entries.count < Self.limit else { return false }
    entries.append(Entry(address: address, origin: origin, isEnabled: true, problem: nil))
    return true
  }
}
