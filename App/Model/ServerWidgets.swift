import Foundation
import MediaKit
import Observation
import RemoteKit
import RemoteModel
import TorrentCore
import TorrentEngine
import WidgetKit

/// Widgets, controls, Shortcuts, the Live Activity and the Share sheet for paired servers, on the Mac, iPhone and iPad.
/// Extensions can't hold this device's key, so the app tells them what it knows of each server, in the shared folder
/// (SharedServers.swift), and does what they ask of one with its own connection. Like WidgetSummary.swift, this isn't part of the
/// Android bridge: Android's app has widgets of its own.
///
/// Only the server that's shown is watched in full, so only its summary is current. The others keep the summary they had when they
/// were shown last, marked with when that was: watching every server would cost data that nobody asked to spend.
@MainActor
final class ServerWidgets {
  /// What the Live Activity follows of the server that's shown, while the app has its connection to it.
  struct Followed: Equatable {
    var server: String
    var name: String
    var active: ActiveTransfers
    var uploadRate: Double
    /// Whether this device may pause and resume there.
    var mayControl: Bool
    /// Whether it came on the connection that's open now. Otherwise nobody knows whether it still moves.
    var isCurrent: Bool
  }

  /// A widget asked for a transfer of a server, which the app shows.
  var onOpen: ((_ server: String, _ transfer: String?) -> Void)?
  /// The server that's shown, for the Live Activity, or nil while this device is.
  var onFollow: ((Followed?) -> Void)?
  private(set) var followed: Followed?

  private weak var servers: RemoteServers?
  private let device: String
  private var paces: [String: WidgetPace] = [:]
  private var written: SharedServers?
  private var isStarted = false
  private var isRunning = false
  private var pending: Task<Void, Never>?
  private var heartbeat: Task<Void, Never>?
  private var observer: OrderObserver?
  /// Each server's video and audio, read once for every value of its state.
  private var media: [String: (value: JSONValue, items: [MediaItem])] = [:]
  /// Servers whose summary is marked as old already, until it's current again.
  private var isOld: Set<String> = []
  /// How long an order waits for its answer. Widgets and Shortcuts give the app about half a minute.
  private static let answerTime: Double = 25
  /// How long a connection of its own waits for the server's transfers after an order, for the widgets.
  private static let lookTime: Duration = .seconds(4)

  /// - Parameter device: What the app calls this device, such as "This Mac", for the choice in widgets and Shortcuts.
  init(device: String) { self.device = device }

  func start(_ servers: RemoteServers) {
    guard !isStarted else { return }
    isStarted = true
    isRunning = true
    self.servers = servers
    ServerOrderDesk.performer = { [weak self] order in
      guard let self else { throw ServerOrderError.gone }
      try await self.perform(order)
    }
    observer = OrderObserver { [weak self] in self?.drain() }
    follow()
    publish()
    drain()
    // So that extensions know the app still takes orders, also while nothing changes.
    heartbeat = Task { [weak self] in
      while !Task.isCancelled {
        try? await Task.sleep(for: .seconds(50))
        guard let self else { return }
        if self.isRunning { self.publishList(force: true) }
      }
    }
  }

  /// The app is about to be suspended, or to quit: the widgets keep what they show, marked with how old it is, and what's asked of a
  /// server needs the app to run again.
  func pause() {
    guard isRunning else { return }
    isRunning = false
    pending?.cancel()
    pending = nil
    for server in written?.servers ?? [] { SharedTransferState.modify(server: server.id) { $0.becomeOld() } }
    paces = [:]
    publishList(force: true)
    reload()
  }

  func resume() {
    guard isStarted, !isRunning else { return }
    isRunning = true
    drain()
    publish()
  }

  // MARK: What the widgets read

  private func follow() {
    guard let servers else { return }
    withObservationTracking {
      _ = servers.shown
      for link in servers.links {
        _ = link.status
        _ = link.transfers
        _ = link.states
        _ = link.isCurrent
        _ = link.server
      }
    } onChange: { [weak self] in
      Task { @MainActor in
        self?.schedule()
        self?.follow()
      }
    }
  }

  /// At most once a second, which is how often the shown server sends its transfers.
  private func schedule() {
    guard pending == nil else { return }
    pending = Task { [weak self] in
      try? await Task.sleep(for: .seconds(1))
      guard let self, !Task.isCancelled else { return }
      pending = nil
      publish()
    }
  }

  private func publish() {
    guard let servers else { return }
    publishList()
    var reloads = false
    var following: Followed?
    for link in servers.links {
      if link.isShown, servers.shown === link, let transfers = link.transfers {
        let (changed, shown) = publish(transfers, of: link)
        reloads = changed || reloads
        following = shown
      } else if !isOld.contains(link.id) {
        // Not watched any more: what its widgets show stays, as it was then.
        isOld.insert(link.id)
        paces[link.id] = nil
        if var state = SharedTransferState.read(server: link.id), state.appIsRunning {
          state.becomeOld()
          state.write(server: link.id)
          reloads = true
        }
      }
    }
    if following != followed {
      followed = following
      onFollow?(following)
    }
    if reloads { reload() }
  }

  /// - Returns: Whether the widgets have to be drawn anew, and what the Live Activity follows.
  private func publish(_ list: TransferList, of link: ServerLink) -> (Bool, Followed) {
    let items = mediaItems(of: link)
    let active = ActiveTransfers(list.torrents, others: Self.moving(items))
    var state = SharedTransferState(
      SessionUpdate(torrents: list.torrents, statistics: list.statistics), media: items, active: active,
      alternativeSpeeds: list.statistics.alternativeSpeedsActive, includeCompleted: servers?.store?.settings.widgetsIncludeCompleted ?? true)
    if !link.isCurrent || !isRunning {
      // Kept from before, or the connection is gone: nothing is said to move.
      state.asOf = link.asOf ?? .now
      state.stop()
    }
    isOld.remove(link.id)
    let pace = paces[link.id] ?? WidgetPace(server: link.id)
    paces[link.id] = pace
    let shown = Followed(
      server: link.id, name: link.name, active: active, uploadRate: list.statistics.uploadRate, mayControl: link.allows("torrent.pauseAll"),
      isCurrent: link.isCurrent)
    #if os(macOS)
    return (pace.publish(state, pause: 15), shown)
    #else
    return (pace.publish(state, pause: 60), shown)
    #endif
  }

  private static func moving(_ items: [MediaItem]) -> [ActiveTransfers.Item] {
    items.filter(\.isRunning).map {
      ActiveTransfers.Item(
        id: $0.id, name: $0.title, direction: .download, progress: $0.state == .converting ? 1 : $0.fraction, rate: $0.bytesPerSecond,
        goal: Double($0.totalBytes ?? 0))
    }
  }

  private func mediaItems(of link: ServerLink) -> [MediaItem] {
    guard let value = link.states["media"] else { return [] }
    if let kept = media[link.id], kept.value == value { return kept.items }
    let items = Self.mediaItems(in: value)
    media[link.id] = (value, items)
    return items
  }

  /// With their speeds, which aren't in their Codable form.
  private static func mediaItems(in value: JSONValue) -> [MediaItem] {
    ServerMirror.mediaItems((try? RemoteStates.media(value, as: MediaItem.self))?.values ?? [], value)
  }

  private func publishList(force: Bool = false) {
    guard let servers else { return }
    var list = SharedServers()
    list.device = device
    list.isRunning = isRunning
    list.shown = servers.shown?.id
    list.servers = servers.links.map {
      SharedServers.Server(id: $0.id, name: $0.name, rights: $0.rights.rawValue, isConnected: $0.isConnected, hasEnded: $0.endedError != nil)
    }
    let previous = written
    if !force, var same = previous {
      same.updated = list.updated
      if same == list { return }
    }
    list.write()
    written = list
    let kept = Set(list.servers.map(\.id))
    if force || Set(previous?.servers.map(\.id) ?? []) != kept {
      // What isn't paired any more leaves the widgets, with everything that was known of it.
      SharedTransferState.removeServers(except: kept)
      paces = paces.filter { kept.contains($0.key) }
      media = media.filter { kept.contains($0.key) }
      isOld = isOld.intersection(kept)
    }
    // Only for what the widgets show of it: whether a server can be reached at this moment isn't among that, and the system
    // allows only so many redraws a day.
    if previous.map({ Self.shape($0) }) != Self.shape(list) { reload() }
  }

  private static func shape(_ list: SharedServers) -> [String] {
    [list.shown ?? "", list.isRunning ? "running" : ""] + list.servers.map { "\($0.id)|\($0.name)|\($0.rights)|\($0.hasEnded)" }
  }

  private func reload() {
    WidgetCenter.shared.reloadAllTimelines()
    ControlCenter.shared.reloadAllControls()
  }

  // MARK: What they ask

  private enum Work {
    // TorrentEngine has a TransferChange of its own, for categories.
    case call(String, JSONValue, RemoteModel.TransferChange?, [TorrentID])
    case magnet(String)
    case open(String?)
  }

  /// Orders that extensions left while the app ran, or just before.
  private func drain() {
    for order in ServerOrders.drain() {
      // Nobody waits for the answer. What the server does shows in the widgets once its state comes back.
      Task { [weak self] in try? await self?.perform(order) }
    }
  }

  /// Does what a widget, control or Shortcut asked of a server, with this device's connection, or says why it can't.
  func perform(_ order: ServerOrder) async throws {
    guard let link = servers?.links.first(where: { $0.id == order.server }) else { throw ServerOrderError.gone }
    let work = try work(for: order.command, on: link)
    try await answer(within: Self.answerTime, from: link.name) { [weak self] in
      guard let self else { return }
      try await run(work, on: link)
    }
  }

  private func work(for command: SharedCommand, on link: ServerLink) throws -> Work {
    let torrents = link.transfers?.torrents ?? []
    let work: Work
    switch command {
    case .pauseAll: work = .call("torrent.pauseAll", [:], .pause, torrents.map(\.id))
    case .resumeAll: work = .call("torrent.resumeAll", [:], .resume, torrents.filter(\.canResume).map(\.id))
    case .pause(let id):
      work =
        isMedia(id, on: link)
        ? .call("media.pause", ["id": .string(id)], nil, []) : .call("torrent.pause", ["ids": .array([.string(id)])], .pause, [TorrentID(rawValue: id)])
    case .resume(let id):
      work =
        isMedia(id, on: link)
        ? .call("media.resume", ["id": .string(id)], nil, []) : .call("torrent.resume", ["ids": .array([.string(id)])], .resume, [TorrentID(rawValue: id)])
    case .setAlternativeSpeeds(let isOn): work = .call("settings.set", ["alternativeSpeedsEnabled": .bool(isOn)], nil, [])
    case .toggleAlternativeSpeeds:
      let isOn = link.transfers?.statistics.alternativeSpeedsActive ?? SharedTransferState.read(server: link.id)?.alternativeSpeeds ?? false
      work = .call("settings.set", ["alternativeSpeedsEnabled": .bool(!isOn)], nil, [])
    case .addMagnet(let uri): work = .magnet(uri)
    case .open(let id): work = .open(id)
    // The app adds it where it shows, so there's nothing for one server in it.
    case .addFromClipboard: work = .open(nil)
    }
    // What the server would refuse anyway isn't sent.
    switch work {
    case .call(let method, let arguments, _, _): guard link.allows(method, arguments) else { throw ServerOrderError.notAllowed(link.name) }
    case .magnet: guard link.allows("torrent.addMagnet") else { throw ServerOrderError.notAllowed(link.name) }
    case .open: break
    }
    return work
  }

  private func isMedia(_ id: String, on link: ServerLink) -> Bool {
    mediaItems(of: link).contains { $0.id == id } || SharedTransferState.read(server: link.id)?.transfers.first { $0.id == id }?.isMedia == true
  }

  private func run(_ work: Work, on link: ServerLink) async throws {
    if case .open(let id) = work {
      servers?.show(link)
      onOpen?(link.id, id)
      return
    }
    // iOS ends the connections while Swirl is away: then a connection of its own, for this alone.
    if link.status == .stopped { return try await once(work, on: link) }
    // The first moments after the app started, before the connection is there.
    var waited = 0
    while !link.isConnected, link.endedError == nil, waited < 40 {
      try await Task.sleep(for: .milliseconds(250))
      waited += 1
    }
    if let error = link.endedError { throw error }
    switch work {
    case .call(let method, let arguments, let change, let ids): try await link.call(method, arguments, change: change, on: ids)
    case .magnet(let uri): _ = try await link.add(magnet: uri, options: RemoteAddOptions())
    case .open: break
    }
  }

  /// One call with a connection that ends right after it. The call has one key for all its tries, so it's done once. What the
  /// server has afterwards goes to the widgets, as of then, if it arrives within a moment.
  private func once(_ work: Work, on link: ServerLink) async throws {
    guard let connector = servers?.connector else { throw ServerLinkError.unavailable }
    let session = ServerSession(server: link.server, as: RemoteServers.me, using: connector, topics: ["media", "update"])
    await session.start()
    do {
      switch work {
      case .call(let method, let arguments, let change, let ids): try await session.call(method, arguments, change: change, on: ids)
      case .magnet(let uri): _ = try await session.add(magnet: uri, options: RemoteAddOptions())
      case .open: break
      }
    } catch {
      await session.stop()
      throw error
    }
    let view = await Self.firstView(of: session, within: Self.lookTime)
    await session.stop()
    guard let view, let transfers = view.transfers else { return }
    let items = view.states["media"].map { Self.mediaItems(in: $0) } ?? []
    var state = SharedTransferState(
      SessionUpdate(torrents: transfers.torrents, statistics: transfers.statistics), media: items,
      active: ActiveTransfers(transfers.torrents, others: Self.moving(items)), alternativeSpeeds: transfers.statistics.alternativeSpeedsActive,
      includeCompleted: servers?.store?.settings.widgetsIncludeCompleted ?? true)
    // The connection ends now, so it's as of now.
    state.asOf = .now
    state.stop()
    state.write(server: link.id)
    reload()
  }

  private nonisolated static func firstView(of session: ServerSession, within time: Duration) async -> ServerSession.View? {
    await withTaskGroup(of: ServerSession.View?.self) { group in
      group.addTask {
        for await view in session.views where view.isCurrent && view.transfers != nil { return view }
        return nil
      }
      group.addTask {
        try? await Task.sleep(for: time)
        return nil
      }
      let first = await group.next() ?? nil
      group.cancelAll()
      return first
    }
  }

  /// Waits for the work at most so long. What was sent may still arrive afterwards, and the server then does it once.
  private func answer(within seconds: Double, from name: String, _ work: @escaping @MainActor @Sendable () async throws -> Void) async throws {
    let race = Race()
    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
      race.continuation = continuation
      race.timer = Task { @MainActor in
        try? await Task.sleep(for: .seconds(seconds))
        if !Task.isCancelled { race.finish(ServerOrderError.noAnswer(name)) }
      }
      Task { @MainActor in
        do {
          try await work()
          race.finish(nil)
        } catch {
          race.finish(error)
        }
      }
    }
  }
}

/// Whichever ends first: the work, or the time for it.
@MainActor
private final class Race {
  var continuation: CheckedContinuation<Void, any Error>?
  var timer: Task<Void, Never>?

  func finish(_ error: (any Error)?) {
    timer?.cancel()
    guard let continuation else { return }
    self.continuation = nil
    if let error { continuation.resume(throwing: error) } else { continuation.resume() }
  }
}

/// Wakes the app when an extension left an order for a server.
@MainActor
private final class OrderObserver {
  private let handler: () -> Void

  init(handler: @escaping () -> Void) {
    self.handler = handler
    CFNotificationCenterAddObserver(
      CFNotificationCenterGetDarwinNotifyCenter(), Unmanaged.passUnretained(self).toOpaque(),
      { _, observer, _, _, _ in
        guard let observer else { return }
        let instance = Unmanaged<OrderObserver>.fromOpaque(observer).takeUnretainedValue()
        Task { @MainActor in instance.handler() }
      },
      ServerOrders.notificationName as CFString, nil, .deliverImmediately)
  }

  deinit {
    CFNotificationCenterRemoveEveryObserver(CFNotificationCenterGetDarwinNotifyCenter(), Unmanaged.passUnretained(self).toOpaque())
  }
}

extension RemoteServers {
  /// A widget's link names the place it showed, so that the app shows that one when it opens: a paired server's ID, or nothing for
  /// this device. Links without it, as from older widgets, change nothing.
  func show(forLink url: URL) {
    guard url.scheme?.lowercased() == "swirl",
      let item = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "server" })
    else { return }
    let id = item.value ?? ""
    if id.isEmpty {
      if shown != nil { show(nil) }
    } else if let link = links.first(where: { $0.id == id }), shown !== link {
      show(link)
    }
  }
}

extension TorrentStore {
  // What widgets, controls and Shortcuts ask of this device, also while a paired server is shown, which the app's own buttons act on.

  func pauseAllHere() {
    media?.pauseAll()
    web?.pauseAll()
    let session = self.session
    Task { await session.pauseAll() }
  }

  func resumeAllHere() {
    media?.resumeAll()
    web?.resumeAll()
    let session = self.session
    Task { await session.resumeAll() }
  }

  func pauseHere(_ ids: [TorrentID]) {
    let session = self.session
    Task { await session.pause(ids) }
  }

  func resumeHere(_ ids: [TorrentID]) {
    let session = self.session
    Task { await session.resume(ids) }
  }

  /// What the Share sheet left, each where the person chose there: what Swirl shows, this device, or a paired server, whose sheet
  /// for its folders and categories shows when the person sees options before adding. Films, songs and web downloads are this
  /// device's own wherever they were meant to go: they can't go up to a server from here.
  /// - Returns: The films and songs, for Video & Audio.
  func receive(_ parcels: [SharedInbox.Parcel]) -> [URL] {
    var files: [URL] = []
    for parcel in parcels {
      let place = SharedSource(parcel.target)
      switch parcel.item {
      case .torrent(let data, let name):
        do {
          switch place {
          case .server(let id):
            guard let link = servers?.links.first(where: { $0.id == id }) else { throw ServerOrderError.gone }
            _ = addOnServer(link, data: data, metainfo: try Metainfo(data: data), sourceName: name)
          case .device:
            showThisDevice()
            try enqueue(data: data, sourceName: name)
          case .shown:
            try enqueue(data: data, sourceName: name)
          }
        } catch {
          presentedError = PresentedError(title: String(localized: "Couldn’t Open “\(name)”"), message: error.localizedDescription)
        }
      case .link(let text):
        if case .server(let id) = place, text.lowercased().contains("magnet:?") {
          guard let link = servers?.links.first(where: { $0.id == id }) else {
            presentedError = PresentedError(title: String(localized: "Couldn’t Add the Magnet Link"), message: ServerOrderError.gone.localizedDescription)
            continue
          }
          #if os(macOS)
          let asks = settings.showAddOptions
          #else
          let asks = settings.showAddOptions || settings.asksWhereToSave
          #endif
          if asks { servers?.magnetTarget = link }
          _ = addOnServer(link, magnets: [text], asks: asks)
        } else {
          if place == .device { showThisDevice() }
          paste(text)
        }
      case .download(let link, let page): web?.open(shared: link, page: page)
      case .file(let folder, let name): files.append(SharedInbox.location(folder: folder, name: name))
      }
    }
    return files
  }

  private func showThisDevice() {
    if remote != nil { servers?.show(nil) }
  }
}
