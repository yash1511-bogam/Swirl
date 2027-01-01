#if os(macOS)
import SystemConfiguration
#elseif os(iOS)
import UIKit
#endif
import Foundation
import Observation
import RemoteKit
import RemoteModel
import TorrentEngine

/// One paired Swirl server as the screens show it: whether it can be reached, with what rights, and, while it's
/// the one that's shown, its transfers. The work is in `ServerSession` (Packages/TorrentKit/Sources/RemoteModel); this follows
/// it on the main actor.
@Observable
@MainActor
final class ServerLink: Identifiable {
  let id: String
  private(set) var server: PairedServer
  private(set) var status = RemoteClient.Status.stopped
  /// Its transfers with this device's changes on top, or nil before anything is known of them.
  private(set) var transfers: TransferList?
  /// The last value of each state, in the bridge's form (Docs/MOBILE.md), for the screens that read them themselves.
  private(set) var states: [String: JSONValue] = [:]
  /// Whether what's shown came on the connection that's open now.
  private(set) var isCurrent = false
  /// When what's shown was last known to be the server's.
  private(set) var asOf: Date?
  /// Whether its transfers are the ones shown, and it's watched in full.
  private(set) var isShown = false

  @ObservationIgnored private var session: ServerSession?
  @ObservationIgnored private var followers: [Task<Void, Never>] = []
  @ObservationIgnored private weak var owner: RemoteServers?

  init(server: PairedServer, owner: RemoteServers) {
    id = server.id
    self.server = server
    self.owner = owner
  }

  var name: String { server.name.isEmpty ? String(localized: "Swirl Server") : server.name }
  var rights: RemoteRight { server.device.rights }

  /// Whether this device may do that there. Anything that devices may never ask from afar is no.
  func allows(_ method: String, _ arguments: JSONValue = [:]) -> Bool { server.allows(method, arguments) }

  /// Trying again wouldn't help: the server removed this device, changed its key, or speaks no version in common.
  var endedError: RemoteError? {
    if case .ended(let error) = status { return error }
    return nil
  }

  var isConnected: Bool { status == .connected }

  // MARK: Connection

  /// Connects, in full while it's shown and otherwise only to know whether it can be reached. Its states are kept on this
  /// device only while it's shown.
  func connect(shown: Bool) {
    guard self.session == nil || shown != isShown else { return }
    isShown = shown
    let previous = self.session
    let cache = shown ? owner?.cache(for: id) : nil
    let next = ServerSession(
      server: server, as: RemoteServers.me, using: owner?.connector ?? RemoteServers.Unavailable(),
      // The others only tell what happens once, such as a transfer that finished, for this device's notifications.
      topics: shown ? RemoteTopics.all.sorted() : RemoteTopics.events.sorted(), cache: cache)
    self.session = next
    for follower in followers { follower.cancel() }
    followers = [
      Task { [weak self] in
        for await view in next.views { self?.apply(view) }
      },
      Task { [weak self] in
        for await event in next.events { self?.handle(event) }
      },
    ]
    Task {
      await previous?.stop()
      await next.start()
    }
  }

  func disconnect() {
    for follower in followers { follower.cancel() }
    followers = []
    let ending = self.session
    self.session = nil
    status = .stopped
    isCurrent = false
    Task { await ending?.stop() }
  }

  /// Forgets what this device kept of the server.
  func forget() async {
    for follower in followers { follower.cancel() }
    followers = []
    let ending = self.session
    self.session = nil
    status = .stopped
    isCurrent = false
    // Before it stops, so that stopping has nothing left to keep.
    await ending?.forget()
    await ending?.stop()
    owner?.cache(for: id)?.remove()
  }

  private func apply(_ view: ServerSession.View) {
    if view.server != server {
      server = view.server
      owner?.save()
    }
    status = view.status
    transfers = view.transfers
    states = view.states
    isCurrent = view.isCurrent
    asOf = view.asOf
    if isShown, owner?.shown === self {
      owner?.store?.show(view.transfers?.torrents ?? [], view.transfers?.statistics ?? SessionStatistics())
      owner?.mirror?.take(view.states)
    }
  }

  private func handle(_ event: ServerSession.Event) {
    // Finished and failed transfers tell, from every paired server, as this device's own do (ServerNotices.swift).
    owner?.onServerEvent?(self, event)
    // One that this device handed to the server and keeps seeding for it may have arrived there (TorrentStore+Remote.swift).
    if event.topic == "completed", let transfer = event.value["id"]?.stringValue { owner?.store?.serverFinished(id, transfer) }
    // The bridge's words for something that went wrong there, such as a torrent file that a feed couldn't add.
    guard isShown, event.topic == "problem", let store = owner?.store else { return }
    let title = event.value["title"]?.stringValue ?? String(localized: "Something Went Wrong")
    store.presentedError = PresentedError(title: "\(name): \(title)", message: event.value["message"]?.stringValue ?? "")
  }

  // MARK: Calls

  /// Calls one of the bridge's methods there. With a change, the transfers look changed at once, and as before again if the
  /// server refuses.
  @discardableResult
  func call(_ method: String, _ arguments: JSONValue = [:], change: RemoteModel.TransferChange? = nil, on ids: [TorrentID] = []) async throws -> JSONValue {
    guard let session else { throw RemoteError.closed }
    do {
      return try await session.call(method, arguments, change: change, on: ids)
    } catch RemoteError.unknownMethod(let name) where RemoteMethods.all[name] == nil {
      throw ServerLinkError.notFromAfar
    }
  }

  /// The same, for a change that answers nothing worth reading.
  func change(_ method: String, _ arguments: [String: JSONValue], change: RemoteModel.TransferChange? = nil, on ids: [TorrentID] = []) async throws {
    try await call(method, .object(arguments), change: change, on: ids)
  }

  /// Sends it, and says why if it doesn't work.
  func perform(_ method: String, _ arguments: JSONValue, change: RemoteModel.TransferChange? = nil, on ids: [TorrentID] = []) {
    Task {
      do { try await call(method, arguments, change: change, on: ids) } catch { report(error) }
    }
  }

  func report(_ error: any Error) {
    owner?.store?.presentedError = PresentedError(title: String(localized: "Couldn’t Do That on “\(name)”"), message: error.localizedDescription)
  }

  func details(for id: TorrentID) async -> TorrentDetails? { try? await session?.details(of: id) }

  /// A piece of a stream that a playing method opened there, or of a part its playlist names, for this device's player
  /// (ServerMirror.swift).
  func readStream(_ id: String, part: String? = nil, offset: Int64, length: Int) async throws -> RemoteStreamChunk {
    guard let session else { throw RemoteError.closed }
    return try await session.read(stream: id, part: part, offset: offset, length: length)
  }

  func add(torrentFile data: Data, options: RemoteAddOptions) async throws -> TorrentID {
    guard let session else { throw RemoteError.closed }
    return try await session.add(torrentFile: data, options: options)
  }

  func add(magnet: String, options: RemoteAddOptions) async throws -> TorrentID {
    guard let session else { throw RemoteError.closed }
    return try await session.add(magnet: magnet, options: options)
  }

  func addingChoices() async throws -> AddingChoices {
    guard let session else { throw RemoteError.closed }
    return try await session.addingChoices()
  }
}

enum ServerLinkError: LocalizedError {
  /// A method that devices may never call from afar, such as one about this device itself.
  case notFromAfar
  /// This system has no way to reach servers yet.
  case unavailable
  /// Files on this device can't go up through a server's cloud connection.
  case uploadHere
  /// Adding and changing a server's cloud connections needs the right to manage it there.
  case connectHere
  /// The file is on the server, which this device can't open or show.
  case filesThere
  /// Nothing of it has arrived on the server yet.
  case notYet
  /// The server answered something this version can't read.
  case unreadable
  /// A feed's item is a page with a video, which the server's Downloads add.
  case videoPage(String)
  /// The server's version of Swirl doesn't offer this to other devices yet.
  case olderServer

  var errorDescription: String? {
    switch self {
    case .notFromAfar: String(localized: "This can’t be done from another device.")
    case .unavailable: String(localized: "Remote control isn’t available on this device.")
    case .uploadHere: String(localized: "Files on this device can’t be uploaded through a server. Upload them to one of this device’s own connections.")
    case .connectHere: String(localized: "Adding and changing a server’s connections needs the right to manage it there.")
    case .filesThere: String(localized: "The file is on the server. Play it here, or open it on the server.")
    case .notYet: String(localized: "Nothing of it has arrived yet. Try again in a moment.")
    case .unreadable: String(localized: "The server sent something this version of Swirl can’t read. Update Swirl on both devices.")
    case .videoPage(let page): String(localized: "This item is a page with a video. Add it in Downloads: \(page)")
    case .olderServer: String(localized: "The server’s version of Swirl can’t do this from another device. Update Swirl on the server.")
    }
  }
}

/// The Swirl servers this device is paired with, and which one is shown instead of this device. Pairing, finding
/// servers in the home network, and what each one is doing.
@Observable
@MainActor
final class RemoteServers {
  private(set) var links: [ServerLink] = []
  /// The server whose transfers are shown, and that every action goes to, or nil for this device.
  private(set) var shown: ServerLink?
  /// Servers that the home network announces, while someone is looking.
  private(set) var found: [Found] = []
  /// Why the home network isn't searched now, in words: remote control's way in the privacy settings doesn't let it.
  private(set) var heldBack: String?
  /// Why remote control can't work here, such as a keychain that refused to make this device's key.
  private(set) var problem: String?
  /// The pairing sheet is open.
  var isPairing = false
  /// A pairing link that was opened, such as from the system camera, waiting for the person to confirm it.
  var invitation: PairingLink?
  /// The transfers whose files move on the shown server, while the person names the folder there.
  var moveTarget: [TorrentID]?
  /// A paired server that the magnet links being added go to instead of this device, chosen in their sheet.
  var magnetTarget: ServerLink?
  /// The shown server's feeds, downloads, cloud and settings, which the screens show instead of this device's (ServerMirror.swift).
  private(set) var mirror: ServerMirror?
  /// Something that happened once on a paired server, such as a transfer that finished there: the app tells of it.
  @ObservationIgnored var onServerEvent: ((ServerLink, ServerSession.Event) -> Void)?

  @ObservationIgnored weak var store: TorrentStore?
  @ObservationIgnored private let folder: URL
  @ObservationIgnored private let defaults: UserDefaults
  @ObservationIgnored private var madeConnector: (any RemoteConnector)?
  @ObservationIgnored private var isUnreadable = false
  @ObservationIgnored private var isRunning = false
  @ObservationIgnored private var browsing: Task<Void, Never>?
  @ObservationIgnored private var stopsBrowser: (() -> Void)?

  /// A server that the home network announced.
  struct Found: Identifiable, Hashable {
    let name: String
    let endpoint: RemoteEndpoint
    /// Which paired server it probably is: anyone can announce anything, so the connection checks the key.
    let paired: String?
    var id: String { name }
  }

  static let listKey = "remoteServers"
  static let shownKey = "remoteShownServer"

  /// - Parameter folder: Where the servers' last states are kept, one file each.
  init(store: TorrentStore, folder: URL, defaults: UserDefaults = .standard) {
    self.store = store
    self.folder = folder
    self.defaults = defaults
    if let data = defaults.data(forKey: Self.listKey) {
      do {
        links = try JSONDecoder().decode([PairedServer].self, from: data).map { ServerLink(server: $0, owner: self) }
      } catch {
        // Written by a newer version, or damaged: it stays as it is, and nothing is saved over it.
        isUnreadable = true
      }
    }
    store.servers = self
  }

  /// Connects to every paired server: the one that's shown in full, the others only to know how they are.
  func start() {
    guard !isRunning else { return }
    isRunning = true
    let chosen = defaults.string(forKey: Self.shownKey).flatMap { id in links.first { $0.id == id } }
    if let chosen { show(chosen) }
    for link in links where link !== shown { link.connect(shown: false) }
  }

  /// While the app isn't on screen, as iOS wants it: every connection ends, and what was shown is kept for the return.
  func suspend() {
    guard isRunning else { return }
    isRunning = false
    for link in links { link.disconnect() }
  }

  func resume() {
    guard !isRunning else { return }
    isRunning = true
    for link in links { link.connect(shown: link === shown) }
  }

  /// Shows a server's transfers instead of this device's, or this device's again with nil.
  func show(_ link: ServerLink?) {
    guard link !== shown || link?.isShown == false else { return }
    let previous = shown
    shown = link
    defaults.set(link?.id, forKey: Self.shownKey)
    store?.selection = []
    // A server shows its transfers; the rest stays this device's until it's shown from there too.
    if link != nil, store?.sidebarSelection?.isTransferList == false { store?.sidebarSelection = .filter(.all) }
    // Its feeds, downloads, cloud and settings in copies of this device's stores, for as long as it's shown.
    if mirror?.link !== link {
      mirror?.end()
      mirror = nil
      if let link, let store { mirror = ServerMirror(link: link, store: store) }
    }
    if isRunning || link != nil {
      previous?.connect(shown: false)
      link?.connect(shown: true)
    }
    if let link {
      store?.show(link.transfers?.torrents ?? [], link.transfers?.statistics ?? SessionStatistics())
    } else {
      store?.showLocal()
    }
  }

  // MARK: Pairing

  /// A pairing link that was opened: the pairing sheet shows it, for the person to confirm.
  func offer(_ invitation: PairingLink) {
    self.invitation = invitation
    isPairing = true
  }

  /// Pairs with the server of a QR code or a pairing link, and shows it.
  func pair(_ invitation: PairingLink) async throws {
    guard invitation.expires > Date() else { throw RemoteError.expired }
    adopt(try await RemotePairing.pair(invitation, as: Self.me, using: try usableConnector()))
  }

  /// Pairs with the eight digits that the server shows, at an address the person typed or that the home network announced.
  func pair(code: String, at endpoint: RemoteEndpoint) async throws {
    adopt(try await RemotePairing.pair(code: code, at: endpoint, as: Self.me, using: try usableConnector()))
  }

  /// "nas.local", "192.168.1.5:7443" or "[fd00::5]", with the usual port when there's none.
  static func endpoint(typed text: String) -> RemoteEndpoint? {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    if let address = RemoteAddress(trimmed) { return .address(address) }
    let host = trimmed.hasPrefix("[") && trimmed.hasSuffix("]") ? String(trimmed.dropFirst().dropLast()) : trimmed
    return RemoteAddress(host: host, port: RemoteProtocol.defaultPort).map(RemoteEndpoint.address)
  }

  private func adopt(_ server: PairedServer) {
    invitation = nil
    if let existing = links.first(where: { $0.id == server.id }) {
      // Paired again, such as after the server removed this device: the new pairing is what counts.
      existing.disconnect()
      links.removeAll { $0 === existing }
      if shown === existing { shown = nil }
    }
    let link = ServerLink(server: server, owner: self)
    links.append(link)
    isUnreadable = false
    save()
    isRunning = true
    show(link)
  }

  /// Leaves the server, as far as it can be reached, and forgets it here.
  func remove(_ link: ServerLink) async {
    // So that the server's list doesn't keep a device that's gone. One that can't be reached forgets it when it's removed there.
    if link.isConnected, link.endedError == nil { _ = try? await link.call("remote.leave") }
    if shown === link { show(nil) }
    await link.forget()
    links.removeAll { $0 === link }
    save()
    // What this device kept seeding for it goes back to the queue.
    store?.tidySendHolds()
  }

  // MARK: Finding servers

  /// Lists the servers that the home network announces, until `stopBrowsing`, where remote control's way lets it look. iOS asks
  /// for the local network permission the first time.
  func startBrowsing() {
    #if canImport(Security)
    guard stopsBrowser == nil else { return }
    let browser = RemoteBrowser()
    stopsBrowser = { browser.stop() }
    browsing = Task { [weak self] in
      for await search in browser.results {
        guard let self else { return }
        switch search {
        case .found(let results):
          heldBack = nil
          found = results.map { result in
            Found(name: result.name, endpoint: result.endpoint, paired: links.first { result.isProbably($0.server) }?.id)
          }
        case .held(let hold):
          found = []
          heldBack = hold.description
        }
      }
    }
    browser.start()
    #endif
  }

  func stopBrowsing() {
    stopsBrowser?()
    stopsBrowser = nil
    browsing?.cancel()
    browsing = nil
    found = []
    heldBack = nil
  }

  // MARK: Keeping

  func save() {
    guard !isUnreadable, let data = try? JSONEncoder().encode(links.map(\.server)) else { return }
    defaults.set(data, forKey: Self.listKey)
  }

  func cache(for id: String) -> StateCache? {
    // The ID is the key's hash in hexadecimal, so it can't lead out of the folder.
    guard id.utf8.count == 64, id.utf8.allSatisfy({ (0x30...0x39).contains($0) || (0x61...0x66).contains($0) }) else { return nil }
    return StateCache(url: folder.appending(path: "\(id).json", directoryHint: .notDirectory))
  }

  // MARK: This device

  /// What opens connections, with this device's key from the keychain. Nil where this system can't.
  var connector: (any RemoteConnector)? {
    if let madeConnector { return madeConnector }
    #if canImport(Security)
    do {
      let connector = TLSConnector(identity: try RemoteIdentity.load())
      madeConnector = connector
      problem = nil
      return connector
    } catch {
      problem = String(localized: "Swirl couldn’t make this device’s key for remote control: \(error.localizedDescription)")
      return nil
    }
    #else
    return nil
    #endif
  }

  private func usableConnector() throws -> any RemoteConnector {
    guard let connector else { throw ServerLinkError.unavailable }
    return connector
  }

  /// Stands in where there's no way to connect, so a link says it can't be reached instead of nothing at all.
  struct Unavailable: RemoteConnector {
    func open(_ endpoint: RemoteEndpoint, pin: Data?) async throws -> any RemoteLink { throw ServerLinkError.unavailable }
  }

  /// This device as servers see it: names only, never anything that identifies it beyond its key.
  static var me: DeviceDescription {
    let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
    let system = ProcessInfo.processInfo.operatingSystemVersion
    #if os(macOS)
    let name = (SCDynamicStoreCopyComputerName(nil, nil) as String?)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    return DeviceDescription(name: name.isEmpty ? "Mac" : name, system: "macOS \(system.majorVersion).\(system.minorVersion)", app: "Swirl \(version)")
    #elseif os(iOS)
    let device = UIDevice.current
    return DeviceDescription(name: device.name, system: "\(device.systemName) \(device.systemVersion)", app: "Swirl \(version)")
    #else
    return DeviceDescription(name: "Swirl", system: "\(system.majorVersion).\(system.minorVersion)", app: "Swirl \(version)")
    #endif
  }
}
