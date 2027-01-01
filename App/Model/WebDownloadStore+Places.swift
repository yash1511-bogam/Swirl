import CloudStorage
import DownloadKit
import Foundation
import Synchronization

/// The person's cloud connections as destinations for web downloads: a file goes straight to its folder while it arrives,
/// without being saved on this device, and a service that loads files from an address itself (`CloudAddressFetching`) can
/// do that instead. The destination's text for DownloadKit is "id|account/path", so that each file knows its download.
final class CloudDownloadPlaces: DownloadStreams {
  /// What's known of a connection without opening it.
  struct Connection: Sendable {
    var name: String
    var provider: CloudProvider
    var host: String
    var port: Int?
    /// Its files are encrypted on this device before the service gets them, which a service that loads one itself can't do.
    var isEncrypted = false
  }

  private struct State {
    var connections: [UUID: Connection] = [:]
    /// Where each file is in the cloud once it's complete, by download.
    var arrivals: [String: String] = [:]
    /// The paths of files on their way, so that two at once don't choose the same name.
    var reserved: Set<String> = []
  }

  /// The services whose drives load files from an address themselves.
  static let fetchingServices: Set<CloudProvider> = [.azure]

  /// Whether a connection of this service loads a file from its address itself, which the add sheets offer then.
  static func fetchesByItself(_ provider: CloudProvider?) -> Bool { provider.map { fetchingServices.contains($0) } ?? false }

  /// The same for one of the person's connections. One that encrypts its files gets the bytes, since the service would keep
  /// what it loaded as it is.
  func fetchesByItself(into account: UUID) -> Bool {
    guard let connection = state.withLock({ $0.connections[account] }) else { return false }
    return !connection.isEncrypted && Self.fetchesByItself(connection.provider)
  }

  private let state = Mutex(State())
  let drive: @Sendable (UUID) async -> (any CloudDrive)?
  /// The limit for everything this device sends to the cloud, which a file's bytes take their turns in on their way.
  let limit: @Sendable () async -> (any CloudBandwidth)?

  init(drive: @escaping @Sendable (UUID) async -> (any CloudDrive)?, limit: @escaping @Sendable () async -> (any CloudBandwidth)? = { nil }) {
    self.drive = drive
    self.limit = limit
  }

  static func place(id: String, location: CloudLocation) -> String { id + "|" + location.text }

  static func parse(_ place: String) -> (id: String, location: CloudLocation)? {
    guard let bar = place.firstIndex(of: "|"), let location = CloudLocation(text: String(place[place.index(after: bar)...])) else { return nil }
    return (String(place[..<bar]), location)
  }

  func update(_ accounts: [CloudAccount]) {
    var connections: [UUID: Connection] = [:]
    for account in accounts where connections[account.id] == nil {
      connections[account.id] = Connection(
        name: account.name, provider: account.provider, host: account[.host].lowercased(), port: Int(account[.port]), isEncrypted: account.encryption != nil)
    }
    state.withLock { $0.connections = connections }
  }

  /// A saved SFTP or FTP connection to this server.
  func connection(for provider: CloudProvider, host: String, port: Int?) -> UUID? {
    let usual = provider == .sftp ? 22 : 21
    return state.withLock { state in
      state.connections.first { $0.value.provider == provider && $0.value.host == host && ($0.value.port ?? usual) == (port ?? usual) }?.key
    }
  }

  // MARK: DownloadStreams

  func open(_ place: String, name: String, size: Int64?, type: String?, resuming: Data?) async throws -> any DownloadStream {
    guard let parsed = Self.parse(place) else { throw DownloadError.destination(reason: String(localized: "This destination isn’t available on this device.")) }
    guard let drive = await drive(parsed.location.account) else { throw DownloadError.destination(reason: CloudError.connectionRemoved.localizedDescription) }
    let resumed = resuming.flatMap { try? JSONDecoder().decode(StreamCheckpoint.self, from: $0) }
    let path: String
    if let resumed {
      path = resumed.path
      state.withLock { _ = $0.reserved.insert(path) }
    } else {
      path = try await freePath(for: name, in: parsed.location, on: drive)
    }
    do {
      let bandwidth = await limit()
      let writer = try await drive.write(to: path, size: size, resuming: resumed?.checkpoint) { _ in }.limited(by: bandwidth)
      return CloudDownloadStream(id: parsed.id, path: path, writer: writer, places: self)
    } catch {
      release(path)
      throw Self.problem(error)
    }
  }

  func fetcher(for place: String) -> (any DownloadFetcher)? {
    guard let parsed = Self.parse(place), fetchesByItself(into: parsed.location.account) else { return nil }
    return CloudPlaceFetcher(id: parsed.id, location: parsed.location, places: self)
  }

  func describe(_ place: String) -> String? { Self.parse(place).flatMap { describe($0.location) } }

  /// "Connection › Folder › Folder", the way the person knows it.
  func describe(_ location: CloudLocation) -> String? {
    guard let name = state.withLock({ $0.connections[location.account]?.name }) else { return nil }
    return ([name] + location.path.split(separator: "/").map(String.init)).joined(separator: " › ")
  }

  // MARK: Names and arrivals

  /// A name in the folder that nothing has, and nothing on its way takes. `name` may lead into folders, which are made.
  func freePath(for name: String, in location: CloudLocation, on drive: any CloudDrive) async throws -> String {
    let parts = name.split(separator: "/").map(String.init).filter { !$0.isEmpty && $0 != "." && $0 != ".." }
    let leaf = parts.last ?? "download"
    let folder = parts.dropLast().reduce(location.path) { CloudPath.join($0, $1) }
    if parts.count > 1 { try? await drive.createFolder(folder) }
    let taken: [String]
    do { taken = CloudPath.taken(try await drive.list(folder)) } catch CloudError.notFound { taken = [] } catch { throw Self.problem(error) }
    return state.withLock { state in
      let reserved = state.reserved.filter { CloudPath.parent($0) == folder }.map(CloudPath.name)
      let path = CloudPath.join(folder, CloudPath.available(leaf, among: taken + reserved))
      state.reserved.insert(path)
      return path
    }
  }

  func release(_ path: String) { state.withLock { _ = $0.reserved.remove(path) } }
  func arrived(_ id: String, at path: String) { state.withLock { $0.arrivals[id] = path } }
  func arrival(of id: String) -> String? { state.withLock { $0.arrivals[id] } }
  func forget(_ id: String) { state.withLock { $0.arrivals[id] = nil } }

  /// What a service says becomes DownloadKit's: worth trying again where it passes by itself, the service's reason otherwise.
  static func problem(_ error: any Error) -> any Error {
    if error is DownloadError || error is CancellationError { return error }
    if let cloud = error as? CloudError, cloud.isTemporary { return DownloadError.network(reason: cloud.localizedDescription) }
    return DownloadError.destination(reason: error.localizedDescription)
  }
}

/// What continues a file in the cloud after an interruption: where it is, and how far the service got.
private struct StreamCheckpoint: Codable {
  var path: String
  var checkpoint: CloudCheckpoint
}

/// One file on its way to the cloud, from its first byte to its last.
private final class CloudDownloadStream: DownloadStream {
  let id: String
  let path: String
  let writer: any CloudWriter
  let places: CloudDownloadPlaces

  init(id: String, path: String, writer: any CloudWriter, places: CloudDownloadPlaces) {
    self.id = id
    self.path = path
    self.writer = writer
    self.places = places
  }

  var start: Int64 { get async { await writer.start } }

  func write(_ data: Data) async throws {
    do { try await writer.write(data) } catch { throw CloudDownloadPlaces.problem(error) }
  }

  func finish() async throws {
    do { try await writer.finish() } catch { throw CloudDownloadPlaces.problem(error) }
    // The service may have given it another free name, if its own was taken by the time it was complete.
    let place = await writer.receipt?.path ?? path
    places.arrived(id, at: place)
    places.release(path)
  }

  func cancel() async {
    await writer.cancel()
    places.release(path)
  }

  func checkpoint() async -> Data? {
    guard let checkpoint = await writer.checkpoint() else { return nil }
    return try? JSONEncoder().encode(StreamCheckpoint(path: path, checkpoint: checkpoint))
  }
}

/// A service that loads the file from its address itself, so its bytes never pass through this device.
private struct CloudPlaceFetcher: DownloadFetcher {
  let id: String
  let location: CloudLocation
  let places: CloudDownloadPlaces

  func canFetch(size: Int64?) -> Bool { (size ?? 0) > 0 }

  func fetch(_ url: URL, name: String, size: Int64?, into place: String, progress: @escaping @Sendable (Int64) -> Void) async throws -> DownloadFetched {
    guard let size, let drive = await places.drive(location.account), let fetching = drive as? any CloudAddressFetching, fetching.canFetch(size: size) else {
      throw DownloadError.destination(reason: String(localized: "This service can’t download this file by itself. Turn that off to download it through this device."))
    }
    let path = try await places.freePath(for: name, in: location, on: drive)
    defer { places.release(path) }
    do {
      let item = try await fetching.fetch(url, to: path, size: size, progress: progress)
      places.arrived(id, at: item.path)
      return DownloadFetched(place: places.describe(CloudLocation(account: location.account, path: item.path)), size: item.size ?? size, file: item.path)
    } catch {
      throw CloudDownloadPlaces.problem(error)
    }
  }

  /// A file the service loaded that doesn't match its checksum goes again, and isn't this download's file any more.
  func remove(_ fetched: DownloadFetched, from place: String) async {
    places.forget(id)
    guard let path = fetched.file, let drive = await places.drive(location.account) else { return }
    try? await drive.delete(CloudItem(path: path, isFolder: false, size: fetched.size))
  }
}

/// An SFTP or FTP server that's one of the person's connections, as a place web downloads load files from: an address such
/// as "sftp://nas.example/~/films/sintel.mkv" signs in the way the connection does. Without such a connection, it says
/// that the server wants a name and password.
struct CloudDownloadSource: DownloadSource {
  let provider: CloudProvider
  let places: CloudDownloadPlaces

  /// One at a time: such servers often allow only a few sessions for one person.
  var connectionsPerServer: Int { 1 }
  static let chunk: Int64 = 1 << 20

  func describe(_ url: URL) async throws -> DownloadSourceFile {
    let (_, item) = try await find(url)
    return DownloadSourceFile(size: item.size, fingerprint: Self.fingerprint(item), name: item.name, readsFromAnywhere: true)
  }

  func read(_ url: URL, from offset: Int64, count: Int64?, fingerprint: String?, into deliver: @escaping @Sendable (Data) async throws -> Bool) async throws {
    let (drive, item) = try await find(url)
    if let fingerprint, fingerprint != Self.fingerprint(item) { throw DownloadError.changed }
    guard let size = item.size else { throw DownloadError.wrongAnswer }
    let end = count.map { min(offset + max($0, 0), size) } ?? size
    var position = max(offset, 0)
    while position < end {
      try Task.checkCancellation()
      let next = min(position + Self.chunk, end)
      let data: Data
      do { data = try await drive.read(item, range: position..<next) } catch { throw CloudDownloadPlaces.problem(error) }
      // A server that sends nothing, or more than was asked for, doesn't have what it said.
      guard !data.isEmpty, Int64(data.count) <= next - position else { throw DownloadError.wrongAnswer }
      position += Int64(data.count)
      guard try await deliver(data) else { return }
    }
  }

  private func find(_ url: URL) async throws -> (any CloudDrive, CloudItem) {
    let host = url.host(percentEncoded: false)?.lowercased() ?? ""
    guard let account = places.connection(for: provider, host: host, port: url.port), let drive = await places.drive(account) else {
      throw DownloadError.needsSignIn(host: host)
    }
    let path = Self.path(of: url)
    guard !path.isEmpty else { throw DownloadError.notFound }
    let items: [CloudItem]
    do { items = try await drive.list(CloudPath.parent(path)) } catch CloudError.notFound { throw DownloadError.notFound } catch { throw CloudDownloadPlaces.problem(error) }
    guard let item = items.first(where: { $0.path == path && !$0.isFolder }) else { throw DownloadError.notFound }
    return (drive, item)
  }

  /// The file's path from the connection's top folder. For FTP that's the folder one signs in to (RFC 1738); for SFTP,
  /// "/~/" is the home folder, where the connection's paths begin.
  static func path(of url: URL) -> String {
    var path = url.path(percentEncoded: false)
    if path.hasPrefix("/~/") { path.removeFirst(3) }
    return path.split(separator: "/").filter { $0 != "." && $0 != ".." }.joined(separator: "/")
  }

  /// Changes whenever the file does, so that parts are only joined while it's the same one.
  static func fingerprint(_ item: CloudItem) -> String { "\(item.size ?? -1)-\(item.modified.map { Int64($0.timeIntervalSince1970) } ?? 0)" }
}

/// Names and passwords, cookies and headers for web downloads, by download. They're only ever written to an encrypted file,
/// and DownloadKit only sends them to the server of the download's own address.
final class WebSignIns: DownloadSignIns {
  private let saved = Mutex<[String: DownloadSignIn]>([:])
  private let vault: SecretFile<[String: DownloadSignIn]>

  init(vault: SecretFile<[String: DownloadSignIn]>) { self.vault = vault }

  func signIn(for download: DownloadID) async -> DownloadSignIn? { saved.withLock { $0[download.rawValue] } }

  /// What was saved. One that can't be opened is put aside, so that new ones can be kept.
  func load() async {
    let vault = vault
    let loaded: [String: DownloadSignIn] = await Task.detached {
      do { return try vault.load() ?? [:] } catch {
        vault.setAside()
        return [:]
      }
    }.value
    // What was given meanwhile is newer.
    saved.withLock { $0.merge(loaded) { current, _ in current } }
  }

  /// - Returns: Whether anything changed that has to be saved.
  @discardableResult
  func set(_ signIn: DownloadSignIn?, for id: String) -> Bool {
    saved.withLock { all in
      let had = all[id] != nil
      all[id] = signIn
      return had || signIn != nil
    }
  }

  func save() async {
    let all = saved.withLock { $0 }, vault = vault
    await Task.detached {
      if all.isEmpty { try? vault.delete() } else { try? vault.save(all) }
    }.value
  }
}

/// The pages web downloads came from, where a new address is looked for when one expires.
final class WebPages: Sendable {
  private let pages = Mutex<[String: URL]>([:])

  func replace(_ all: [(String, URL)]) { pages.withLock { $0 = Dictionary(all, uniquingKeysWith: { first, _ in first }) } }
  func note(_ page: URL?, for id: String) { pages.withLock { $0[id] = page } }

  /// The file's new address on the page it came from, if the page still links a file of that name. DownloadKit only goes
  /// on with it if it's the same file.
  func renew(_ id: DownloadID, _ url: URL, with inspector: LinkInspector) async -> URL? {
    guard let page = pages.withLock({ $0[id.rawValue] }), let links = try? await inspector.pageLinks(page) else { return nil }
    let name = url.lastPathComponent
    return links.links.first { $0.url.lastPathComponent == name && $0.url != url }?.url
  }
}

// MARK: A new address for a download

extension WebDownloadStore {
  /// A new address for a download's file, such as one the person got from the website once its link expired and none was
  /// found on its page. It's only used once it shows that it has the same file (`DownloadEngine.replaceLink`); then the
  /// download goes on where it stopped, or waits with the rest while everything is held back. Why it isn't is thrown.
  /// - Parameter typedByPerson: The person typed it, so it may be on this device or in the same network.
  func replaceLink(_ text: String, of id: String, typedByPerson: Bool = false) async throws {
    guard let url = Self.address(text), url.scheme?.lowercased() != "magnet" else { throw DownloadError.notWebAddress }
    if let server { return try await server.replaceLink(url, of: id, typedByPerson: typedByPerson) }
    guard let download = download(id) else { return }
    let (address, embedded) = DownloadSignIn.split(url)
    let had = await signIns.signIn(for: DownloadID(id))
    let signIn = Self.signIn(for: address, from: download.status.url, had: had, embedded: embedded)
    // What the system loads from the old address comes back first (iOS).
    stopSystem(id)
    try await engine.replaceLink(address, of: DownloadID(id), typedByPerson: typedByPerson, signIn: signIn)
    // It waits paused until the sign-in for the new address is in place.
    if signIns.set(signIn, for: id) { saveSignIns() }
    change(id) { $0.hasSignIn = signIn != nil }
    if waiting != nil {
      change(id) { $0.isHeld = true }
      publish()
    } else {
      await engine.resume(DownloadID(id))
    }
  }

  /// What signs a new address in: the download's own where it's the same site, with a name and password written into the new
  /// address in place of its own; on another site only what's written into the address, since nothing else was given for it.
  nonisolated static func signIn(for address: URL, from old: URL, had: DownloadSignIn?, embedded: DownloadSignIn?) -> DownloadSignIn? {
    var signIn = isSameSite(address, old) ? had : nil
    if let embedded {
      var merged = signIn ?? DownloadSignIn()
      merged.user = embedded.user
      merged.password = embedded.password
      signIn = merged
    }
    return signIn.flatMap { $0.isEmpty ? nil : $0 }
  }

  /// Whether two addresses are of one site, which a sign-in belongs to: the same scheme, host and port.
  nonisolated static func isSameSite(_ one: URL, _ other: URL) -> Bool {
    func site(_ url: URL) -> String? {
      guard let scheme = url.scheme?.lowercased(), let host = url.host(percentEncoded: false)?.lowercased(), !host.isEmpty else { return nil }
      let port = url.port ?? (scheme == "https" ? 443 : scheme == "http" ? 80 : -1)
      return "\(scheme)://\(host):\(port)"
    }
    guard let first = site(one) else { return false }
    return first == site(other)
  }
}

extension CloudStore {
  /// The service of the connection that a place is in, where that service loads a file from its address itself, for the add
  /// sheets' "Let the service fetch it". Nil for a folder, for a connection that encrypts its files, here or on the paired
  /// server whose it is, and for every other service.
  func fetchingService(for location: SaveLocation?) -> CloudProvider? {
    guard case .cloud(let place)? = location, let connection = account(place.account), !connection.isEncrypted,
      CloudDownloadPlaces.fetchesByItself(connection.provider)
    else { return nil }
    return connection.provider
  }
}
