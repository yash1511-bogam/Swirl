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
  @ObservationIgnored private let saves = Saves()
  @ObservationIgnored private var loading: Task<Void, Never>?
  private static let logger = Logger(subsystem: "Swirl", category: "Cloud")

  /// Uploads that were begun at the services and never finished, whose parts are kept there.
  @ObservationIgnored let unfinished: UnfinishedUploadList
  /// The limit for uploads to the cloud, which everything this device sends there takes its bytes from besides the transfers,
  /// whose engine applies it itself (CloudUploadLimit.swift). Nil until the engine starts, and in a server's copy.
  @ObservationIgnored var uploadLimit: (any CloudBandwidth)?
  /// The paired server whose connections this copy shows, or nil for this device's own (ServerMirror.swift).
  @ObservationIgnored weak var server: ServerMirror?

  /// - Parameter isServers: A copy that shows a paired server's connections (ServerMirror.swift). It keeps no notes of
  ///   unfinished uploads and learns no keys of servers, which stay this device's own store's.
  init(url: URL, isServers: Bool = false) {
    vault = SecretFile(url: url)
    unfinished = UnfinishedUploadList(notes: isServers ? nil : url.deletingLastPathComponent().appending(path: "Unfinished Uploads.vault"))
    unfinished.drive = { [drives] in drives[$0] }
    if !isServers { LearnedServerKeys.shared.onChange { [weak self] in _ = Task { @MainActor [weak self] in await self?.keepLearnedKeys() } } }
  }

  /// Unlocks the saved connections. Transfers that use them wait for this.
  func load() async {
    // A server's copy has its connections from the server, and no saved ones here.
    if server != nil { return }
    if let loading { return await loading.value }
    let task = Task {
      let result = await Task.detached { [vault] in Result { try vault.load() ?? [] } }.value
      switch result {
      case .success(let saved):
        accounts = saved
        drives.replace(with: saved)
      case .failure(let error):
        vaultProblem = error as? CloudError ?? .vaultDamaged
        Self.logger.error("Couldn't open the saved connections: \(error.kindForLog, privacy: .public) \(String(describing: error), privacy: .private)")
      }
    }
    loading = task
    await task.value
  }

  func account(_ id: UUID?) -> CloudAccount? { accounts.first { $0.id == id } }
  /// The connections that files can go to and be browsed: not those of services Swirl no longer works with.
  var places: [CloudAccount] { accounts.filter { $0.retired == nil } }
  func drive(_ id: UUID) -> (any CloudDrive)? {
    if let server { return server.drive(id) }
    return drives[id]
  }

  /// What the paired server has, in the copy that shows it (ServerMirror.swift). This device's own store never gets it.
  func show(server accounts: [CloudAccount]) { self.accounts = accounts }

  /// Checks a connection by really saving something there, then keeps it.
  /// - Parameter fingerprint: Of the server's key, if the person said that it's the right one.
  /// - Returns: Whether its keys can also delete files.
  func connect(_ account: CloudAccount, trusting fingerprint: String? = nil) async throws -> Bool {
    // A paired server's copy: the server checks and keeps it, with the right to manage it (ServerMirror+Connections.swift).
    if let server { return try await server.connect(account, trusting: fingerprint, shell: nil) }
    var account = account
    // Before a password is sent, the person has to say that it's the right server: by its fingerprint, the one they typed, or
    // again when its key changed (CloudStore+ServerKeys.swift). An authority they trust can vouch for it instead, and a server
    // in between is said yes to on its own, first.
    if account.provider == .sftp, account.hostKey == nil || account.ssh?.jumpHost.map({ $0.hostKey == nil }) == true || fingerprint != nil {
      account = try await account.confirmingServers(fingerprint, saved: savedServerKeys(of: account))
    }
    // A WebDAV server's own certificate, such as a NAS's, is only taken once the person said yes to its fingerprint.
    if account.provider == .webdav, let fingerprint, !fingerprint.isEmpty { account.hostKey = fingerprint }
    let drive = try account.makeDrive()
    let canDelete: Bool
    do { canDelete = try await drive.validate() } catch {
      await drive.close()
      // A Mac's ssh only says that the key changed. The form shows which key the server has now.
      throw await account.explaining(error, saved: account.hostKey)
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

  /// Removes a connection with what it saved. One of a service Swirl no longer works with goes the same way, without asking it
  /// anything.
  func remove(_ id: UUID) async throws {
    if let server { return try await server.removeConnection(id) }
    try await save(accounts.filter { $0.id != id })
    if let drive = drives.remove(id) { await drive.close() }
  }

  /// Keeps the connections a backup brought that aren't here yet, without trying them first, so that a restore also works
  /// offline. One that's here already stays as it is, because its keys may be newer than the backup's.
  /// - Returns: The ones that were added.
  func restore(_ restored: [CloudAccount]) async throws -> [CloudAccount] {
    await load()
    var all = accounts, added: [CloudAccount] = []
    for account in restored where !all.contains(where: { $0.id == account.id }) {
      all.append(account)
      added.append(account)
    }
    guard !added.isEmpty else { return [] }
    if vaultProblem != nil { vault.setAside() }
    try await save(all)
    vaultProblem = nil
    for account in added { if let drive = try? account.makeDrive() { drives.set(account.id, drive) } }
    return added
  }

  func save(_ all: [CloudAccount]) async throws {
    // Shown at once, so that a save that comes meanwhile starts from this one and not from what was before.
    let before = accounts
    accounts = all
    do {
      try await saves.run { [vault] in if all.isEmpty { try vault.delete() } else { try vault.save(all) } }
    } catch {
      accounts = before
      throw error
    }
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

  /// Seals the keys of buffers that transfers to the cloud keep between launches with this device's own keys, like the
  /// connections'.
  nonisolated static var keySealing: KeySealing {
    KeySealing(seal: { try SecretData.seal($0) }, open: { try SecretData.open($0) })
  }

  /// Lets the torrent engine reach the connections.
  nonisolated var torrentDestinations: @Sendable (String) -> TorrentDestinationResult {
    { [drives] text in
      guard let location = CloudLocation(text: text), let drive = drives[location.account] else {
        return .unavailable(message: String(localized: "The cloud connection for this transfer was removed. Add it again, or remove the transfer and choose another place for it."))
      }
      // A service Swirl no longer works with: the transfer stops there, and says why.
      if let problem = drive.retirement { return .unavailable(message: problem) }
      return .ready(CloudTorrentDestination(drive: drive, folder: location.path, account: location.account)) { ($0 as? CloudError)?.isTemporary == true }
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

/// Writes the connections' encrypted file one save after another, away from the main thread.
private actor Saves {
  func run(_ work: @Sendable () throws -> Void) throws { try work() }
}

/// Sends a torrent's files to a cloud folder.
struct CloudTorrentDestination: TorrentDestination {
  let drive: any CloudDrive
  let folder: String
  /// The connection, which reading from it counts for (CloudTorrentDestination+Reading.swift).
  var account: UUID?

  /// As many files side by side as the service takes.
  var filesAtOnce: Int { drive.filesAtOnce }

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
    let isContinued = bookmark?.checkpoint != nil
    // A file that's already there is never replaced, and neither is one that's still on its way.
    if !isContinued { target = CloudPath.join(parent, CloudPath.available(CloudPath.name(target), among: CloudPath.taken(there))) }
    // What the writer keeps counts in the transfer's account, next to the pieces it's sent.
    let account = TransferMemoryScope.current.map(BudgetMemory.account(for:))
    for tries in 1...4 {
      do {
        let writer = try await CloudMemoryScope.$current.withValue(account) {
          try await drive.write(to: target, size: size, resuming: bookmark?.checkpoint) { _ in }
        }
        return Sink(writer: writer, path: target, isContinued: isContinued)
      } catch CloudError.alreadyExists where !isContinued && tries < 4 {
        // Something took the name since the folder was looked at.
        target = try await drive.freeName(like: target)
      } catch CloudError.notFound where isContinued {
        // The service threw away what it had of the file, which it does after a while. The file starts again.
        throw UnfinishedFileIsGone(CloudError.notFound(CloudPath.name(target)))
      }
    }
    throw CloudError.alreadyExists(CloudPath.name(target))
  }

  /// Expired sign-ins, full storage and missing rights wait for the person and are explained. A service that's down or
  /// busy is tried again with growing breaks, for days.
  func problem(with error: any Error) -> DestinationProblem? {
    guard let error = error as? CloudError else { return nil }
    switch error {
    case .invalidCredentials: return .signIn
    case .storageFull: return .full
    case .accessDenied, .readOnly: return .rights
    case .offline, .timedOut, .hostNotFound, .refused, .busy, .server: return .temporary
    case .route(_, let waits): return waits ? .temporary : .permanent
    default: return error.isTemporary ? .temporary : .permanent
    }
  }

  private struct Arrived: TorrentFileSink {
    var place: String
    var start: Int64
    /// It was found complete, as large as it should be, but nothing else could be compared.
    var check: FileCheck { .sizeMatches }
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
    /// What the writer said once the file was complete.
    private let arrival = Locked<CloudReceipt?>(nil)

    init(writer: any CloudWriter, path: String, isContinued: Bool) {
      self.writer = writer
      self.path = path
      self.isContinued = isContinued
    }

    /// It can have got another free name at the end, if its own was taken by then.
    var place: String { arrival.withLock { $0?.path } ?? path }
    var check: FileCheck { arrival.withLock { $0?.verification.fileCheck } ?? .notChecked }
    var start: Int64 { get async { await writer.start } }
    var memoryNeed: Int { writer.memoryNeed }
    func write(_ data: Data) async throws { try await checked { try await writer.write(data) } }
    /// The pieces' memory goes to the writer, which gives it back once the service has the bytes.
    func write(_ data: Data, counted hold: MemoryHold) async throws { try await checked { try await writer.write(data, counted: EngineHold(hold)) } }
    func finish() async throws {
      try await checked { try await writer.finish() }
      let receipt = await writer.receipt
      arrival.withLock { $0 = receipt }
    }
    /// Services only keep unfinished files for a while.
    private func checked(_ work: () async throws -> Void) async throws {
      do { try await work() } catch let error as CloudError {
        if isContinued, case .notFound = error { throw UnfinishedFileIsGone(error) }
        switch error {
        // Someone else took the name while this was on its way, or what arrived isn't what was sent and was removed again.
        // It starts again, with another name if that's needed.
        case .alreadyExists, .damaged:
          await writer.cancel()
          throw UnfinishedFileIsGone(error)
        default: throw error
        }
      }
    }
    func cancel() async { await writer.cancel() }
    func checkpoint() async -> Data? {
      guard let data = try? JSONEncoder().encode(Bookmark(path: path, checkpoint: await writer.checkpoint())) else { return nil }
      return try? SecretData.seal(data)
    }
  }
}
