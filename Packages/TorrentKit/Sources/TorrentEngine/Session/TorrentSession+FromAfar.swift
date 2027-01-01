import Foundation
import NetworkRoute

/// What a paired device that doesn't manage this one adds from afar: a torrent or a link, a tracker or a peer (Docs/REMOTE.md,
/// "Rights"). It can't have this device visit itself or its own network, so all of it has to be on the internet:
///
/// - A peer is an address in numbers, connected to as it is, so it's checked once, here. A link's peers that aren't on the
///   internet are left out, and so are those it names by a name, which could lead anywhere by the time they're connected to.
/// - A tracker's name may lead somewhere else at every announcement. It's refused here when it leads nearby now, and marked,
///   so that every announcement and redirect checks again (`ResumeState.internetOnlyTrackers`, TrackerHTTP+Internet.swift).
///   The trackers of a torrent or link are marked too.
/// - The DHT nodes of a torrent file are asked only where they're on the internet, names after a lookup
///   (`ResumeState.internetOnlyNodes`, DHTNode+Internet.swift).
/// - A torrent or link that's here already keeps what it has: nothing from afar is merged into it.
///
/// Web seeds keep to the internet anyway unless the person typed them (`torrent.addWebSeed` needs the right to manage).
extension TorrentSession {
  public func add(torrentFile data: Data, options: AddTorrentOptions, keepingToTheInternet: Bool) async throws -> TorrentID {
    guard keepingToTheInternet else { return try await add(torrentFile: data, options: options) }
    if let metainfo = try? Metainfo(data: data), controllers[metainfo.info.infoHashes.id] != nil { throw SessionError.duplicate(metainfo.info.name) }
    var options = options
    options.keepsToTheInternet = true
    return try await add(torrentFile: data, options: options)
  }

  public func add(magnet: String, options: AddTorrentOptions, keepingToTheInternet: Bool) async throws -> TorrentID {
    guard keepingToTheInternet else { return try await add(magnet: magnet, options: options) }
    let link: MagnetLink
    do {
      link = try MagnetLink(magnet)
    } catch {
      throw SessionError.invalidTorrent(error.localizedDescription)
    }
    if controllers[link.infoHashes.id] != nil { throw SessionError.duplicate(link.displayName ?? link.infoHashes.id.rawValue) }
    var options = options
    options.keepsToTheInternet = true
    return try await add(magnet: Self.keepingPeersOnTheInternet(link, own: ownAddresses), options: options)
  }

  /// Adds a tracker. One from afar has to lead to the internet now, and keeps to it from then on.
  /// - Throws: `RouteError.localDestination` for one that leads to this device or its network, `RouteError.badDestination` for
  ///   what's no tracker's address.
  public func addTracker(_ id: TorrentID, url: String, keepingToTheInternet: Bool) async throws {
    guard keepingToTheInternet else { return await addTracker(id, url: url) }
    guard url.utf8.count <= 4_096, TrackerURL.isSupported(url), let address = URL(string: url) else { throw RouteError.badDestination }
    try await Nearby.check(address, for: .trackers, allowsUDP: true, router: network.router.withLock { $0 })
    await controllers[id]?.addTracker(url, keepingToTheInternet: true)
  }

  /// Adds a peer. One from afar has to be an address in numbers on the internet, and not one of this device's own.
  public func addPeer(_ id: TorrentID, address: PeerAddress, keepingToTheInternet: Bool) async throws {
    if keepingToTheInternet, !Nearby.isOnTheInternet(numeric: address.host, own: ownAddresses) { throw RouteError.localDestination }
    await addPeer(id, address: address)
  }

  /// This device's addresses, as the engine and the route see them.
  var ownAddresses: [NumericAddress] {
    network.factory.monitor.current.addresses.compactMap { NumericAddress($0.host) } + Nearby.ownAddresses(network.router.withLock { $0 })
  }

  /// The identities of trackers, each once, or nil for none.
  static func identities(_ urls: [String]) -> [String]? {
    var seen = Set<String>()
    let found = urls.map { TrackerURL.identity($0) }.filter { seen.insert($0).inserted }
    return found.isEmpty ? nil : found
  }

  /// The link as it's added, with only the peers (`x.pe`) that are addresses in numbers on the internet. The rest of it is as
  /// the link has it, as far as the engine reads it.
  static func keepingPeersOnTheInternet(_ link: MagnetLink, own: [NumericAddress]) -> String {
    let allowed = CharacterSet.urlQueryAllowed.subtracting(CharacterSet(charactersIn: "&=+?"))
    let kept = link.peers.filter { peer in
      // "host:port", with an IPv6 address in brackets or without: the port is what's after the last colon.
      guard let colon = peer.lastIndex(of: ":"), UInt16(peer[peer.index(after: colon)...]) != nil else { return false }
      return Nearby.isOnTheInternet(numeric: String(peer[..<colon]), own: own)
    }
    return ([link.uri] + kept.compactMap { $0.addingPercentEncoding(withAllowedCharacters: allowed).map { "x.pe=" + $0 } }).joined(separator: "&")
  }
}

extension TorrentController {
  /// A tracker from afar, which goes to the internet only, also after the app starts again. One the transfer has already stays
  /// as it is.
  func addTracker(_ url: String, keepingToTheInternet: Bool) async {
    guard await trackers.add(url, keepingToTheInternet: keepingToTheInternet) else { return }
    resume.trackers = await trackers.trackerTiers
    resume.internetOnlyTrackers = await trackers.internetOnlyList
    resumeDirty = true
    saveResume()
    environment.stateChanged()
  }
}
