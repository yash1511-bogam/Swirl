import Foundation
import RemoteKit
import RemoteModel
import TorrentCore
import TorrentEngine

/// What the transfer screens do, sent to the paired server that's shown instead of this device, as the Android
/// bridge's methods (Docs/MOBILE.md). A change shows at once and is taken back if the server refuses (ServerSession). What
/// only this device can do, such as showing files in the Finder, does nothing while a server is shown, and the screens say so.
extension TorrentStore {
  /// The paired server whose transfers are shown, or nil for this device's.
  var remote: ServerLink? { servers?.shown }

  /// Shows this device's transfers again, as its engine last had them.
  func showLocal() { show(localUpdate?.torrents ?? [], localUpdate?.statistics ?? SessionStatistics()) }

  /// Sends a change of these transfers to the shown server.
  /// - Parameters:
  ///   - includingIDs: False for methods about every transfer, which take no list of them.
  ///   - single: For methods about one transfer, which take its `id`: each one gets a call of its own.
  func sendToServer(
    _ method: String, _ ids: [TorrentID], _ change: RemoteModel.TransferChange? = nil, _ arguments: [String: JSONValue] = [:], includingIDs: Bool = true,
    single: Bool = false
  ) {
    guard let remote, !(includingIDs && ids.isEmpty) else { return }
    if single {
      for id in ids {
        var all = arguments
        all["id"] = .string(id.rawValue)
        remote.perform(method, .object(all), change: change, on: [id])
      }
      return
    }
    var all = arguments
    if includingIDs { all["ids"] = .array(ids.map { .string($0.rawValue) }) }
    remote.perform(method, .object(all), change: change, on: ids)
  }

  /// One call for each set of labels that results, since `torrent.setLabels` gives every transfer of a call the same ones.
  func relabelOnServer(_ chosen: [TorrentSnapshot], adding label: String?, removing removed: String?) {
    var groups: [[String]: [TorrentID]] = [:]
    for torrent in chosen {
      var labels = torrent.labels
      if let removed { labels.removeAll { $0 == removed } }
      if let label, !labels.contains(label) { labels.append(label) }
      groups[labels, default: []].append(torrent.id)
    }
    for (labels, ids) in groups {
      sendToServer("torrent.setLabels", ids, .relabel(adding: label, removing: removed), ["labels": .array(labels.map { .string($0) })])
    }
  }

  // MARK: One transfer's details

  func setFilePriorities(_ id: TorrentID, _ changes: [Int: FilePriority]) {
    if remote != nil {
      let priorities = Dictionary(changes.map { (String($0.key), JSONValue.integer(Int64($0.value.rawValue))) }, uniquingKeysWith: { first, _ in first })
      return sendToServer("torrent.setFilePriorities", [id], nil, ["priorities": .object(priorities)], single: true)
    }
    let session = self.session
    Task { await session.setFilePriorities(id, changes) }
  }

  func renameFile(_ id: TorrentID, index: Int, to name: String) async throws {
    if let remote { return try await remote.change("torrent.renameFile", ["id": .string(id.rawValue), "index": .integer(Int64(index)), "name": .string(name)]) }
    try await session.renameFile(id, index: index, to: name)
  }

  func rename(_ id: TorrentID, to name: String) async throws {
    if let remote { return try await remote.change("torrent.rename", ["id": .string(id.rawValue), "name": .string(name)], change: .name(name), on: [id]) }
    try await session.rename(id, to: name)
  }

  func addPeer(_ id: TorrentID, address: PeerAddress) {
    if remote != nil { return sendToServer("torrent.addPeer", [id], nil, ["host": .string(address.host), "port": .integer(Int64(address.port))], single: true) }
    let session = self.session
    Task { await session.addPeer(id, address: address) }
  }

  func addTracker(_ id: TorrentID, url: String) {
    if remote != nil { return sendToServer("torrent.addTracker", [id], nil, ["url": .string(url)], single: true) }
    let session = self.session
    Task { await session.addTracker(id, url: url) }
  }

  func removeTracker(_ id: TorrentID, url: String) {
    if remote != nil { return sendToServer("torrent.removeTracker", [id], nil, ["url": .string(url)], single: true) }
    let session = self.session
    Task { await session.removeTracker(id, url: url) }
  }

  /// Gives one tracker another address in every transfer that has it, and says in how many. A shown server does it in its own.
  func replaceTracker(_ old: String, with new: String) async throws -> Int {
    guard let remote else { return await session.replaceTracker(old, with: new) }
    let answer = try await remote.call("trackers.replace", ["old": .string(old), "new": .string(new)])
    guard let changed = answer["changed"]?.intValue, changed >= 0 else { throw ServerLinkError.unreadable }
    return changed
  }

  /// The shown device's list of extra trackers from its address, and how fetching it went.
  func extraTrackerList() async -> ExtraTrackerList {
    guard let remote else { return await session.extraTrackerList() }
    guard let answer = try? await remote.call("trackers.extraList") else { return ExtraTrackerList() }
    return Self.extraTrackers(in: answer) ?? ExtraTrackerList()
  }

  /// Fetches that list again now, from the settings' address or a new one. Nil when a server couldn't be asked, which it says.
  func updateExtraTrackers(from address: String?) async -> ExtraTrackerList? {
    guard let remote else { return await session.updateExtraTrackers(from: address) }
    do {
      let answer = try await remote.call("trackers.updateExtraList", Self.extraTrackerArguments(address))
      guard let list = Self.extraTrackers(in: answer) else { throw ServerLinkError.unreadable }
      return list
    } catch {
      remote.report(error)
      return nil
    }
  }

  /// Whether that may be asked for. A new address is a place for a server to visit, which needs the right to manage it.
  func canUpdateExtraTrackers(from address: String?) -> Bool { allowsShown("trackers.updateExtraList", Self.extraTrackerArguments(address)) }

  /// {address?}: without one, the server takes the address in its settings.
  static func extraTrackerArguments(_ address: String?) -> JSONValue {
    guard let address else { return [:] }
    return ["address": .string(address)]
  }

  /// {address, trackers, updated?, tried?, problem?} of a server's answer, or nil when it isn't one.
  static func extraTrackers(in value: JSONValue) -> ExtraTrackerList? {
    guard let address = value["address"]?.stringValue, let trackers = value["trackers"]?.arrayValue, trackers.count <= TrackerSettings.limit else { return nil }
    func date(_ name: String) -> Date? {
      // Seconds since 1970. Years beyond any date a list can have are a mistake.
      value[name]?.doubleValue.flatMap { abs($0) < 1e11 ? Date(timeIntervalSince1970: $0) : nil }
    }
    var list = ExtraTrackerList()
    list.address = address
    list.trackers = trackers.compactMap(\.stringValue).filter(TrackerURL.isSupported)
    list.updated = date("updated")
    list.tried = date("tried")
    list.problem = value["problem"]?.stringValue.map { String($0.split(whereSeparator: \.isNewline).joined(separator: " ").prefix(500)) }
    return list
  }

  /// Bytes per second, nil for no limit.
  func setLimits(_ id: TorrentID, download: Int?, upload: Int?) {
    if remote != nil {
      var arguments: [String: JSONValue] = [:]
      if let download { arguments["download"] = .integer(Int64(download)) }
      if let upload { arguments["upload"] = .integer(Int64(upload)) }
      return sendToServer("torrent.setLimits", [id], .limits(download: download, upload: upload), arguments, single: true)
    }
    let session = self.session
    Task { await session.setLimits(id, download: download, upload: upload) }
  }

  func setSeedingGoals(_ id: TorrentID, ratio: Double?, minutes: Int?) {
    if remote != nil {
      var arguments: [String: JSONValue] = [:]
      if let ratio { arguments["ratio"] = JSONValue(ratio) }
      if let minutes { arguments["minutes"] = .integer(Int64(minutes)) }
      return sendToServer("torrent.setSeedingGoals", [id], .seedingGoals(ratio: ratio, minutes: minutes), arguments, single: true)
    }
    let session = self.session
    Task { await session.setSeedingGoals(id, ratio: ratio, minutes: minutes) }
  }

  /// Where a file of a transfer is on this device. A server's files aren't on it.
  func fileURL(for id: TorrentID, file index: Int) async -> URL? {
    if remote != nil { return nil }
    return await session.fileURL(for: id, file: index)
  }

  // MARK: Adding on a server

  /// A torrent file for the shown server: the sheet for its folders and categories (ServerAddSheet), or straight to where the
  /// server puts new transfers when nobody is asked.
  func addOnServer(_ remote: ServerLink, data: Data, metainfo: Metainfo, sourceName: String) -> Task<Bool, Never>? {
    if settings.showAddOptions {
      pendingTorrents.append(PendingTorrent(data: data, metainfo: metainfo, sourceName: sourceName, server: remote.id))
      return nil
    }
    return Task {
      do {
        selection = [try await remote.add(torrentFile: data, options: RemoteAddOptions())]
        return true
      } catch {
        presentedError = PresentedError(title: String(localized: "Couldn’t Add the Torrent"), message: error.localizedDescription)
        return (error as? RemoteError)?.isDuplicate == true
      }
    }
  }

  /// Magnet links for the shown server, the same way: its sheet shows them in place of this device's.
  func addOnServer(_ remote: ServerLink, magnets links: [String], asks: Bool) -> Task<Bool, Never>? {
    if asks {
      magnetDraft = links.joined(separator: "\n")
      isAddingMagnet = true
      return nil
    }
    return Task {
      var isThere = true
      for link in links {
        do {
          selection = [try await remote.add(magnet: link, options: RemoteAddOptions())]
        } catch {
          presentedError = PresentedError(title: String(localized: "Couldn’t Add the Magnet Link"), message: error.localizedDescription)
          if (error as? RemoteError)?.isDuplicate != true { isThere = false }
        }
      }
      return isThere
    }
  }

  // MARK: Send To

  /// The other places these transfers can go: every paired server that may add, and this device while a server is shown.
  func sendTargets() -> [ServerLink?] {
    let servers = (servers?.links ?? []).filter { $0 !== remote && $0.allows("torrent.addMagnet") }
    var targets: [ServerLink?] = remote == nil ? [] : [nil]
    targets.append(contentsOf: servers.map { Optional($0) })
    return targets
  }

  /// Hands transfers to another of the person's Swirls: a server, or with nil this device. The torrent file goes where this
  /// device has it, otherwise the magnet link, with how each one runs: paused or not, labels, priority, order and skipped
  /// files. The data comes from the swarm, in which the one that has it now is a peer too, and this device stays one for a
  /// server until it has the data (`stayPeer`).
  /// - Returns: How many are there now.
  @discardableResult
  func send(_ ids: [TorrentID], to target: ServerLink?) async -> Int {
    let chosen = torrents.filter { ids.contains($0.id) }
    let isFromHere = remote == nil
    var sent = 0
    for torrent in chosen {
      let files = await details(for: torrent.id)?.files ?? []
      let skipped = Dictionary(files.filter { $0.priority != .normal }.map { ($0.index, $0.priority) }, uniquingKeysWith: { first, _ in first })
      let startsPaused = [.paused, .stopped, .error].contains(torrent.activity)
      do {
        if let target {
          var options = RemoteAddOptions()
          options.startPaused = startsPaused
          options.sequential = torrent.isSequential
          options.labels = torrent.labels
          options.priority = torrent.priority
          options.filePriorities = skipped
          var file: Data?
          if isFromHere { file = await session.torrentFile(for: torrent.id) }
          let added: TorrentID
          if let file, file.count <= RemoteAddOptions.maximumTorrentFile {
            added = try await target.add(torrentFile: file, options: options)
          } else {
            added = try await target.add(magnet: torrent.magnetURI, options: options)
          }
          if isFromHere, !startsPaused { await stayPeer(of: torrent, at: added, on: target) }
        } else {
          var options = AddTorrentOptions()
          if let place = categories.placeForAdding(links: [torrent.magnetURI], named: torrent.name) {
            options.save(to: place.location)
            options.placeIsChosen = place.isChosen
          } else {
            options.save(to: settings.downloadLocation)
          }
          options.startPaused = startsPaused
          options.sequential = torrent.isSequential
          options.labels = torrent.labels
          options.priority = torrent.priority
          options.filePriorities = skipped
          _ = try await session.add(magnet: torrent.magnetURI, options: options)
        }
        sent += 1
      } catch let error as RemoteError where error.isDuplicate {
        sent += 1
      } catch SessionError.duplicate {
        sent += 1
      } catch {
        presentedError = PresentedError(title: String(localized: "Couldn’t Send “\(torrent.name)”"), message: error.localizedDescription)
      }
    }
    return sent
  }

  /// Keeps this device a peer of a transfer it handed to a server until the server has the data: the server is told where this
  /// device listens, where its rights there and this device's route allow it, at the address in the server's network that the
  /// server lets a device name for itself (OwnPeer.swift). The transfer goes on here past the queue and its seeding goals until
  /// the server says it finished there (`SendHolds`), unless the person forced it, who then decides when it stops.
  private func stayPeer(of torrent: TorrentSnapshot, at remote: TorrentID, on target: ServerLink) async {
    let own = statistics
    if own.isListening, own.route.acceptsIncoming, own.listenPort >= 1_024, target.allows("torrent.addPeer"),
      let host = OwnPeer.address(toward: target.server.endpoints)
    {
      // Without it, the server still finds this device in the swarm.
      try? await target.change("torrent.addPeer", ["id": .string(remote.rawValue), "host": .string(host), "port": .integer(Int64(own.listenPort))])
    }
    guard !torrent.isForceStarted else { return }
    var holds = Self.sendHolds
    holds.add(server: target.id, there: remote.rawValue, here: torrent.id.rawValue, at: Date())
    Self.sendHolds = holds
    await session.forceStart([torrent.id])
  }

  /// A server said that a transfer finished there (RemoteServers.swift): one this device kept seeding for it goes back to the
  /// queue and its seeding goals, and so do those of servers that aren't paired any more or that waited a week. Not one that the
  /// person paused since, which ended its forcing already.
  func serverFinished(_ server: String, _ id: String) { endHolds { $0.finished(server: server, there: id) } }

  /// The same for the holds of servers that aren't paired any more, and those that waited a week, such as after a server was removed.
  func tidySendHolds() { endHolds { _ in [] } }

  private func endHolds(_ ending: (inout SendHolds) -> [String]) {
    var holds = Self.sendHolds
    // Until this device's transfers are known, nothing is ended, since nothing could go back to the queue.
    let own = remote == nil ? torrents : localUpdate?.torrents ?? []
    guard !holds.holds.isEmpty, !own.isEmpty else { return }
    let ended = ending(&holds) + holds.tidy(paired: Set((servers?.links ?? []).map(\.id)), now: Date())
    guard !ended.isEmpty else { return }
    Self.sendHolds = holds
    let forced = own.filter { ended.contains($0.id.rawValue) && $0.isForceStarted && ![.paused, .stopped, .error].contains($0.activity) }.map(\.id)
    guard !forced.isEmpty else { return }
    let session = self.session
    Task { await session.resume(forced) }
  }

  /// Kept with the settings, so that the holds also end after Swirl started again. What can't be read holds nothing.
  private static var sendHolds: SendHolds {
    get { UserDefaults.standard.data(forKey: "sendHolds").flatMap { try? JSONDecoder().decode(SendHolds.self, from: $0) } ?? SendHolds() }
    set { UserDefaults.standard.set(try? JSONEncoder().encode(newValue), forKey: "sendHolds") }
  }
}
