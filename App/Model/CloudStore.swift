import CloudStorage
import Foundation
import OSLog
import Observation
import TorrentEngine

/// The connected cloud services. Their keys are only ever saved in an encrypted file: see `SecretFile`.
@Observable
@MainActor
final class CloudStore {
  private(set) var accounts: [CloudAccount] = []
  /// Set when saved connections couldn't be opened.
  private(set) var vaultProblem: CloudError?
  /// The folder to show in the browser, for when something else wants to point at it.
  var shownFolder: CloudLocation?

  /// Goes up when files were deleted elsewhere in the app, so the browser knows to look again.
  var changes = 0

  /// The connections and services whose details are open, by their `id`.
  var openForms: Set<String> = []

  @ObservationIgnored let playback = CloudPlayback()
  @ObservationIgnored private let vault: SecretFile<[CloudAccount]>
  @ObservationIgnored private let drives = CloudDrives()
  @ObservationIgnored private var loading: Task<Void, Never>?
  private static let logger = Logger(subsystem: "Swirl", category: "Cloud")

  init(url: URL) { vault = SecretFile(url: url) }

  /// Unlocks the saved connections. Transfers that use them wait for this.
  func load() async {
    if let loading { return await loading.value }
    let task = Task {
      let result = await Task.detached { [vault] in Result { try vault.load() ?? [] } }.value
      switch result {
      case .success(let saved):
        accounts = saved
        drives.replace(with: saved)
      case .failure(let error):
        vaultProblem = error as? CloudError ?? .vaultDamaged
        Self.logger.error("Couldn't open the saved connections: \(String(describing: error), privacy: .public)")
      }
    }
    loading = task
    await task.value
  }

  func account(_ id: UUID?) -> CloudAccount? { accounts.first { $0.id == id } }
  func drive(_ id: UUID) -> (any CloudDrive)? { drives[id] }

  /// Checks a connection by really saving something there, then keeps it.
  /// - Parameter fingerprint: Of the server's key, if the person said that it's the right one.
  /// - Returns: Whether its keys can also delete files.
  func connect(_ account: CloudAccount, trusting fingerprint: String? = nil) async throws -> Bool {
    var account = account
    // SFTP has no certificates. Before a password is sent, the person has to say that it's the right server.
    if account.provider == .sftp, account.hostKey == nil {
      let key = try await account.serverKey()
      guard key.fingerprint == fingerprint else { throw CloudError.unknownServer(host: key.host, fingerprint: key.fingerprint) }
      account.hostKey = key.line
    }
    let drive = try account.makeDrive()
    let canDelete: Bool
    do { canDelete = try await drive.validate() } catch {
      await drive.close()
      throw error
    }
    try Task.checkCancellation()
    if let key = await drive.sftpHostKey { account.hostKey = key }
    var all = accounts
    if let index = all.firstIndex(where: { $0.id == account.id }) { all[index] = account } else { all.append(account) }
    // Nothing is worth keeping of connections that can't be opened anymore.
    if vaultProblem != nil { vault.setAside() }
    try await save(all)
    vaultProblem = nil
    drives.set(account.id, drive)
    return canDelete
  }

  func remove(_ id: UUID) async throws {
    try await save(accounts.filter { $0.id != id })
    if let drive = drives.remove(id) { await drive.close() }
  }

  private func save(_ all: [CloudAccount]) async throws {
    try await Task.detached { [vault] in if all.isEmpty { try vault.delete() } else { try vault.save(all) } }.value
    accounts = all
  }

  /// "Backblaze B2 › Films", for showing where something goes.
  func title(of location: CloudLocation) -> String {
    let name = account(location.account)?.name ?? String(localized: "Removed Connection")
    return location.path.isEmpty ? name : "\(name) › \(location.path.replacingOccurrences(of: "/", with: " › "))"
  }

  #if DEBUG
  func addSample(_ account: CloudAccount, _ drive: any CloudDrive) {
    accounts.append(account)
    drives.set(account.id, drive)
  }
  #endif

  /// Lets the torrent engine reach the connections.
  nonisolated var torrentDestinations: @Sendable (String) -> TorrentDestinationResult {
    { [drives] text in
      guard let location = CloudLocation(text: text), let drive = drives[location.account] else {
        return .unavailable(message: String(localized: "The cloud connection for this transfer was removed. Add it again, or remove the transfer and choose another place for it."))
      }
      return .ready(CloudTorrentDestination(drive: drive, folder: location.path)) { ($0 as? CloudError)?.isTemporary == true }
    }
  }
}

/// Open connections, for use from anywhere.
final class CloudDrives: Sendable {
  private let all = Locked<[UUID: any CloudDrive]>([:])

  subscript(id: UUID) -> (any CloudDrive)? { all.withLock { $0[id] } }
  func set(_ id: UUID, _ drive: any CloudDrive) { all.withLock { $0[id] = drive } }
  func remove(_ id: UUID) -> (any CloudDrive)? { all.withLock { $0.removeValue(forKey: id) } }
  func replace(with accounts: [CloudAccount]) {
    let drives = accounts.compactMap { account in (try? account.makeDrive()).map { (account.id, $0) } }
    all.withLock { $0 = Dictionary(uniqueKeysWithValues: drives) }
  }
}

/// Sends a torrent's files to a cloud folder.
struct CloudTorrentDestination: TorrentDestination {
  let drive: any CloudDrive
  let folder: String

  /// Kept between launches to continue a file. Some services put an address in it that lets anyone add to
  /// the upload, so it's encrypted.
  private struct Bookmark: Codable {
    var path: String
    /// Nil before the first part has arrived.
    var checkpoint: CloudCheckpoint?
  }

  func open(_ path: [String], size: Int64, resuming data: Data?) async throws -> any TorrentFileSink {
    var target = path.reduce(folder, CloudPath.join)
    let bookmark = data.flatMap { try? SecretData.open($0) }.flatMap { try? JSONDecoder().decode(Bookmark.self, from: $0) }
    if let bookmark { target = bookmark.path }
    let parent = CloudPath.parent(target)
    let there: [CloudItem]
    do { there = try await drive.list(parent) } catch CloudError.notFound { there = [] }
    // A file only gets its name once it's complete. It can be there before the app noted that.
    if bookmark != nil, let item = there.first(where: { $0.path == target && !$0.isFolder }), item.size == size { return Arrived(place: target, start: size) }
    // A file that's already there is never replaced.
    if bookmark?.checkpoint == nil { target = CloudPath.join(parent, CloudPath.available(CloudPath.name(target), among: there.map(\.name))) }
    let writer = try await drive.write(to: target, size: size, resuming: bookmark?.checkpoint) { _ in }
    return Sink(writer: writer, path: target, isContinued: bookmark?.checkpoint != nil)
  }

  private struct Arrived: TorrentFileSink {
    var place: String
    var start: Int64
    func write(_ data: Data) async throws {}
    func finish() async throws {}
    func cancel() async {}
    func checkpoint() async -> Data? { nil }
  }

  func delete(_ path: [String], size: Int64, place: String?) async throws {
    let target = place ?? path.reduce(folder, CloudPath.join), parent = CloudPath.parent(target)
    let items: [CloudItem]
    do { items = try await drive.list(parent).filter { !$0.isFolder } } catch CloudError.notFound { return }
    var found = items.filter { $0.path == target }
    if place == nil {
      // From before its place was noted. If the name was taken then, the file got a number, and the one with the name
      // is someone else's. Only a file that can't be mistaken for another one is deleted.
      found = items.filter { $0.size == size && CloudPath.isAvailable($0.name, insteadOf: CloudPath.name(target)) }
      if found.count > 1 { throw CloudError.unclearFile(CloudPath.name(target)) }
    }
    for item in found { do { try await drive.delete(item) } catch CloudError.notFound {} }
    // The torrent's own folders go with their last file. On some services they'd stay behind, empty.
    var inside = parent
    for _ in path.dropLast() {
      guard (try? await drive.list(inside))?.isEmpty == true,
        let empty = (try? await drive.list(CloudPath.parent(inside)))?.first(where: { $0.isFolder && $0.path == inside })
      else { break }
      do { try await drive.delete(empty) } catch { break }
      inside = CloudPath.parent(inside)
    }
  }

  private struct Sink: TorrentFileSink {
    let writer: any CloudWriter
    let path: String
    let isContinued: Bool
    var place: String { path }
    var start: Int64 { get async { await writer.start } }
    func write(_ data: Data) async throws { try await checked { try await writer.write(data) } }
    func finish() async throws { try await checked { try await writer.finish() } }
    /// Services only keep unfinished files for a while.
    private func checked(_ work: () async throws -> Void) async throws {
      do { try await work() } catch let error as CloudError {
        if isContinued, case .notFound = error { throw UnfinishedFileIsGone(error) }
        // Someone else took the name while this was on its way. It starts again with another name.
        if case .alreadyExists = error {
          await writer.cancel()
          throw UnfinishedFileIsGone(error)
        }
        throw error
      }
    }
    func cancel() async { await writer.cancel() }
    func checkpoint() async -> Data? {
      guard let data = try? JSONEncoder().encode(Bookmark(path: path, checkpoint: await writer.checkpoint())) else { return nil }
      return try? SecretData.seal(data)
    }
  }
}
