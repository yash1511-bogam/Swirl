#if os(Android)
import Android
#elseif os(Linux)
import Glibc
#else
import Darwin
#endif
import Foundation
import NetworkRoute
import OSLog
import Synchronization

/// Blocklists and lasting bans, as one more policy in front of the route: the factory asks it about every connection,
/// listener, datagram and arrival, and whatever is on a list or banned doesn't go and doesn't come in. That's peers by TCP
/// and uTP, both ways, and DHT nodes; trackers and web seeds too when `BlocklistSettings.appliesToServers` says so. A new
/// list or ban closes what's open to such an address at once.
///
/// The lists are compiled into tables that are mapped into memory (`AddressTable`), so that a lookup is a binary search
/// without anything made on the heap. Each list keeps its last good version on disk: a download or import that's damaged
/// changes nothing. While the tables are made ready at the start, peers and DHT nodes wait, so that nothing reaches an
/// address before it's clear that it isn't on a list.
///
/// None of this makes anyone anonymous: those who watch swarms do it from addresses no list knows.
final class AddressFilter: Sendable {
  /// What the filter needs of its session once that starts: where to keep what it learns, the route to load lists, and
  /// whether the network is mobile data.
  struct Environment: Sendable {
    var database: ResumeDatabase
    var router: @Sendable () -> NetworkRouter
    var network: @Sendable () -> NetworkState
    /// What people see changed, such as a list that was loaded, so that the apps hear it soon.
    var statusChanged: @Sendable () -> Void = {}
  }

  /// What's known of one list, kept in the library under `recordsKey`.
  struct Record: Codable, Sendable, Hashable {
    var id: UUID
    var entries: Int?
    var skipped = 0
    var updated: Date?
    var tried: Date?
    var problem: String?
    var etag: String?
    var lastModified: String?
    /// The address the version on disk came from. Another one is loaded anew.
    var url: String?
  }

  private struct SavedRecords: Codable {
    var version = 1
    var lists: [Record]
  }

  private struct State {
    var settings: BlocklistSettings
    var table: AddressTable?
    var isPreparing: Bool
    var bans: [AddressKey: AddressBan] = [:]
    var bansRevision = 0
    var shared = SharedAddresses()
    var records: [UUID: Record] = [:]
    var updating: Set<UUID> = []
    /// Lists imported while running, which the apps put in the settings right after: their files stay until then.
    var imported: Set<UUID> = []
    var waitsForWiFi = false
    var environment: Environment?
    var changed: (@Sendable () -> Void)?
  }

  static let bansKey = "addressBans"
  static let recordsKey = "blocklists"
  /// How often the loop looks whether a list is due and a ban has ended.
  static let loopInterval: Duration = .seconds(15 * 60)
  /// A list that couldn't be loaded is tried again after this long, or sooner if it never was.
  static let retryAfterFailure: TimeInterval = 3600
  static let retryNeverLoaded: TimeInterval = 10 * 60

  /// Where lists and their tables are kept. Nil keeps lists out, for tests and sessions without a library.
  let folder: URL?
  private let state: Mutex<State>
  private let chain = Mutex<Task<Void, Never>?>(nil)
  private let loop = Mutex<Task<Void, Never>?>(nil)
  private let saving = Mutex<Task<Void, Never>?>(nil)
  private let logger = Logger(subsystem: "Swirl", category: "Blocklists")

  init(folder: URL? = nil, settings: BlocklistSettings = BlocklistSettings()) {
    self.folder = folder
    let settings = settings.tidied
    // Nothing is known of the lists before they're opened: until then, peers wait.
    state = Mutex(State(settings: settings, isPreparing: folder != nil && !settings.enabledLists.isEmpty))
  }

  static let listedMessage = String(localized: "This address is on a blocklist.")

  // MARK: The policy

  /// The answer for one request, at once: refused if it's banned or on a list, waiting while the lists are made ready.
  func decide(_ request: NetworkRequest) -> NetworkDecision {
    guard case .address(let address) = request.target else { return .direct }
    let isServer: Bool
    switch request.traffic {
    case .peer, .dht: isServer = false
    case .tracker: isServer = true
    // Only ever on the local network.
    case .localDiscovery, .portMapping: return .direct
    }
    // This device, and addresses that are only in examples, which no peer has and the route asks about.
    guard let key = AddressKey(address.host), !key.isLoopback, !key.isDocumentation else { return .direct }
    let found = state.withLock { state in
      (table: state.table, ban: isServer ? nil : state.bans[key], isPreparing: state.isPreparing, applies: !isServer || state.settings.appliesToServers)
    }
    if let ban = found.ban, ban.isActive() { return .refused(String(localized: "This address is banned: \(ban.reasonText)")) }
    guard found.applies, !key.isExemptFromLists else { return .direct }
    if found.isPreparing { return .wait }
    if let table = found.table, table.contains(key) { return .refused(Self.listedMessage) }
    return .direct
  }

  /// Whether a peer at this address is kept away now, so that transfers don't even try it.
  func blocks(_ address: PeerAddress) -> Bool {
    let request = NetworkRequest(traffic: .peer, direction: .outgoing, transport: .tcp, target: .address(address), isPrivate: nil)
    if case .refused = decide(request) { return true }
    return false
  }

  /// Why a server that's asked over HTTP, such as a tracker or a web seed, may not be asked, with `appliesToServers` on; nil
  /// if it may. Its address is checked if it's written in numbers, and otherwise every address its name has, looked up the
  /// way the route says. Through a proxy, which looks names up itself, only addresses in numbers can be checked.
  func refusal(forServer url: URL, factory: NetworkFactory) async -> String? {
    guard state.withLock({ $0.settings.appliesToServers }), let host = url.host, !host.isEmpty else { return nil }
    let port = UInt16(clamping: url.port ?? (url.scheme?.lowercased() == "https" ? 443 : 80))
    let addresses: [PeerAddress]
    if AddressKey(host) != nil {
      addresses = [PeerAddress(host: host, port: port)]
    } else {
      guard let found = try? await factory.resolve(host, port: port, traffic: .tracker) else { return nil }
      addresses = found
    }
    for address in addresses {
      let request = NetworkRequest(traffic: .tracker, direction: .outgoing, transport: .tcp, target: .address(address), isPrivate: nil)
      if case .refused(let why) = decide(request) { return why }
    }
    return nil
  }

  /// The same for one address that a server's name led to, or that's written in numbers, which web seeds ask about
  /// before every request and after every redirect. Nil if it may be asked, or if servers aren't checked.
  func refusal(forServerAddress host: String) -> String? {
    guard state.withLock({ $0.settings.appliesToServers }), AddressKey(host) != nil else { return nil }
    let request = NetworkRequest(traffic: .tracker, direction: .outgoing, transport: .tcp, target: .address(PeerAddress(host: host, port: 80)), isPrivate: nil)
    if case .refused(let why) = decide(request) { return why }
    return nil
  }

  func watch(_ changed: @escaping @Sendable () -> Void) { state.withLock { $0.changed = changed } }

  /// The factory asks again about everything that's open, and wakes whoever waits.
  private func announceChange() {
    state.withLock { $0.changed }?()
  }

  private func statusChanged() {
    state.withLock { $0.environment }?.statusChanged()
  }

  // MARK: Starting and settings

  /// Reads the bans and what's known of the lists from the library, makes the lists ready and loads those that are due.
  func start(_ environment: Environment) async {
    let database = environment.database
    let bans = (try? await database.value(for: Self.bansKey)).flatMap { try? JSONDecoder().decode(SavedBans.self, from: $0) }?.bans ?? []
    let records = (try? await database.value(for: Self.recordsKey)).flatMap { try? JSONDecoder().decode(SavedRecords.self, from: $0) }?.lists ?? []
    let now = Date()
    state.withLock { state in
      state.environment = environment
      for ban in bans {
        guard let key = AddressKey(ban.address), ban.ends.map({ $0.addingTimeInterval(BanRules.memory) > now }) ?? true else { continue }
        state.bans[key] = ban
      }
      for record in records where state.records[record.id] == nil { state.records[record.id] = record }
      state.bansRevision += 1
    }
    if !bans.isEmpty { announceChange() }
    serially { [weak self] in await self?.rebuild() }
    restartLoop()
  }

  /// Ends the loop and saves the bans one last time.
  func stop() async {
    loop.withLock { loop in
      loop?.cancel()
      loop = nil
    }
    saving.withLock { $0?.cancel() }
    await saveBans()
  }

  /// Other lists, another interval, or servers checked or not, while everything runs.
  func apply(_ new: BlocklistSettings) {
    let new = new.tidied
    let old = state.withLock { state in
      defer { state.settings = new }
      return state.settings
    }
    guard old != new else { return }
    state.withLock { $0.imported.subtract(new.lists.map(\.id)) }
    if old.appliesToServers != new.appliesToServers { announceChange() }
    if old.lists != new.lists { serially { [weak self] in await self?.rebuild() } }
    restartLoop()
  }

  // MARK: Bans

  /// Bans an address by hand, for every transfer, until `ends` or until it's lifted. False if it's no address in numbers.
  @discardableResult
  func ban(_ host: String, until ends: Date?, context: String?) -> Bool {
    guard let key = AddressKey(host), !key.isLoopback else { return false }
    let ban = AddressBan(address: key.description, reason: .byHand, ends: ends, context: context, isShared: key.isCarrierShared)
    state.withLock { state in
      state.bans[key] = ban
      Self.keepWithinLimit(&state.bans)
      state.bansRevision += 1
    }
    logger.info("Banned \(key.description, privacy: .private(mask: .hash)) by hand")
    bansChanged()
    return true
  }

  /// A ban that comes by itself, for what a peer did: longer each time within a month, short for an address that many
  /// people share. One by hand stays as it is.
  @discardableResult
  func banAutomatically(_ host: String, for reason: AddressBan.Reason, context: String?, now: Date = Date()) -> AddressBan? {
    guard let key = AddressKey(host), !key.isLoopback else { return nil }
    let ban = state.withLock { state -> AddressBan? in
      let earlier = state.bans[key]
      if let earlier, earlier.reason == .byHand, earlier.isActive(at: now) { return nil }
      let isShared = state.shared.isShared(key, now: now)
      let strikes = (earlier.flatMap { $0.isAutomatic ? $0.strikes : nil } ?? 0) + 1
      let length = BanRules.duration(for: reason, strikes: strikes, isShared: isShared)
      let ban = AddressBan(
        address: key.description, reason: reason, started: now, ends: now.addingTimeInterval(length), strikes: strikes, context: context, isShared: isShared)
      state.bans[key] = ban
      Self.keepWithinLimit(&state.bans)
      state.bansRevision += 1
      return ban
    }
    guard let ban else { return nil }
    logger.notice(
      "Banned \(key.description, privacy: .private(mask: .hash)) for \(ban.reason.rawValue, privacy: .public), \(ban.strikes, privacy: .public) times")
    bansChanged()
    return ban
  }

  /// Lifts a ban, whatever it was for. What's remembered of it goes too.
  func lift(_ host: String) {
    guard let key = AddressKey(host) else { return }
    let removed = state.withLock { state -> Bool in
      guard state.bans.removeValue(forKey: key) != nil else { return false }
      state.bansRevision += 1
      return true
    }
    if removed { bansChanged() }
  }

  func liftAll() {
    let removed = state.withLock { state -> Bool in
      guard !state.bans.isEmpty else { return false }
      state.bans.removeAll()
      state.bansRevision += 1
      return true
    }
    if removed { bansChanged() }
  }

  /// The bans that hold now, the latest first.
  func activeBans(at now: Date = Date()) -> [AddressBan] {
    state.withLock { state in state.bans.values.filter { $0.isActive(at: now) } }.sorted { $0.started > $1.started }
  }

  /// A peer connected with this ID, which says whether many share its address.
  func saw(_ peerID: Data, at host: String) {
    guard let key = AddressKey(host) else { return }
    state.withLock { $0.shared.saw(peerID, at: key) }
  }

  /// Bans that ended a month ago are forgotten. Ones that ended just now let their address in again by themselves.
  func sweepBans(now: Date = Date()) {
    let changed = state.withLock { state -> Bool in
      let before = state.bans.count
      state.bans = state.bans.filter { $0.value.ends.map { $0.addingTimeInterval(BanRules.memory) > now } ?? true }
      guard state.bans.count != before else { return false }
      state.bansRevision += 1
      return true
    }
    if changed { scheduleSave() }
  }

  /// Ended ones go first, then the oldest that came by themselves; those by hand stay unless there's nothing else.
  private static func keepWithinLimit(_ bans: inout [AddressKey: AddressBan]) {
    guard bans.count > BanRules.largestCount else { return }
    let now = Date()
    let order = bans.sorted { left, right in
      let leftRank = left.value.isActive(at: now) ? (left.value.isAutomatic ? 1 : 2) : 0
      let rightRank = right.value.isActive(at: now) ? (right.value.isAutomatic ? 1 : 2) : 0
      return leftRank != rightRank ? leftRank < rightRank : left.value.started < right.value.started
    }
    for (key, _) in order.prefix(bans.count - BanRules.largestCount) { bans[key] = nil }
  }

  private func bansChanged() {
    // Whatever is open to a banned address closes now, in every transfer.
    announceChange()
    scheduleSave()
  }

  /// Bans come in groups, such as from a swarm full of bad data, so they're saved a moment after the last one.
  private func scheduleSave() {
    let task = Task(priority: .utility) { [weak self] in
      guard (try? await Task.sleep(for: .seconds(2))) != nil else { return }
      await self?.saveBans()
    }
    saving.withLock { saving in
      saving?.cancel()
      saving = task
    }
  }

  private func saveBans() async {
    let (bans, database) = state.withLock { state in (Array(state.bans.values), state.environment?.database) }
    guard let database, let data = try? JSONEncoder().encode(SavedBans(bans: bans)) else { return }
    do { try await database.setValue(data, for: Self.bansKey) } catch {
      logger.error("Couldn’t save the bans: \(error.kindForLog, privacy: .public)")
    }
  }

  // MARK: What people see

  var status: BlocklistStatus {
    let now = Date()
    return state.withLock { state in
      var status = BlocklistStatus()
      status.lists = state.settings.lists.map { source in
        var list = BlocklistStatus.List(id: source.id)
        let record = state.records[source.id]
        list.entries = record?.entries
        list.updated = record?.updated
        list.skipped = record?.skipped ?? 0
        list.problem = record?.problem
        list.isUpdating = state.updating.contains(source.id)
        list.nextUpdate = source.isEnabled ? Self.due(source, record, state.settings) : nil
        return list
      }
      status.ipv4Ranges = state.table?.ipv4Count ?? 0
      status.ipv6Ranges = state.table?.ipv6Count ?? 0
      status.isPreparing = state.isPreparing
      status.bans = state.bans.values.count { $0.isActive(at: now) }
      status.bansRevision = state.bansRevision
      status.waitsForWiFi = state.waitsForWiFi
      return status
    }
  }

  /// When a list from the web is loaded next by itself: at once if it never was, a while after a failure, and otherwise
  /// after the interval. Nil for imported lists, and while lists are only loaded by hand.
  static func due(_ source: BlocklistSource, _ record: Record?, _ settings: BlocklistSettings) -> Date? {
    guard let url = source.url else { return nil }
    guard let record, record.url == url.absoluteString, let updated = record.updated else {
      // Never loaded from this address: at once, or a little after the last try.
      return record?.tried.map { $0.addingTimeInterval(retryNeverLoaded) } ?? .distantPast
    }
    guard settings.updateHours > 0 else { return nil }
    let regular = updated.addingTimeInterval(TimeInterval(settings.updateHours) * 3600)
    if let tried = record.tried, tried > updated, record.problem != nil { return max(regular, tried.addingTimeInterval(retryAfterFailure)) }
    return regular
  }

  // MARK: Lists

  private func fileURL(_ id: UUID, _ ending: String) -> URL? { folder?.appending(path: "\(id.uuidString).\(ending)") }

  /// The folder, before anything is written there. Lists can be loaded again, so they stay out of the device's backups.
  private func prepareFolder() {
    guard let folder else { return }
    try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    Self.keepOutOfBackups(folder)
  }

  /// Loads lists from the web now: those named, or every one that's on. Without `byHand`, only those that are due, and
  /// only on a network that isn't mobile data, unless they were never loaded.
  func update(_ ids: [UUID]? = nil, byHand: Bool) async {
    let (settings, records, environment) = state.withLock { ($0.settings, $0.records, $0.environment) }
    guard let environment else { return }
    let now = Date()
    let network = environment.network()
    var waits = false
    let lists = settings.enabledLists.filter { source in
      guard source.url != nil, ids?.contains(source.id) ?? true else { return false }
      if byHand { return true }
      guard let due = Self.due(source, records[source.id], settings), due <= now, network.isAvailable else { return false }
      let isFirst = records[source.id]?.updated == nil
      if (network.isExpensive || network.isConstrained) && !isFirst {
        waits = true
        return false
      }
      return true
    }
    state.withLock { $0.waitsForWiFi = waits }
    guard !lists.isEmpty else { return }
    await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
      serially { [weak self] in
        guard let self else { return done.resume() }
        var loaded = false
        for source in lists {
          if await self.load(source, environment: environment) { loaded = true }
        }
        if loaded { await self.rebuild() }
        done.resume()
      }
    }
  }

  /// Takes a file as the list `id`. If it can't be read, nothing changes and this says why; a list that was imported
  /// before keeps its last good version.
  func importList(_ id: UUID, from file: URL) async throws -> BlocklistStatus.List {
    guard folder != nil else { throw BlocklistProblem.missingFile }
    let result = Locked<Result<BlocklistStatus.List, any Error>>(.failure(BlocklistProblem.missingFile))
    await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
      serially { [weak self] in
        guard let self else { return done.resume() }
        do {
          let list = try self.take(file, as: id)
          result.withLock { $0 = .success(list) }
          await self.rebuild()
        } catch {
          result.withLock { $0 = .failure(error) }
        }
        done.resume()
      }
    }
    let outcome = result.withLock { $0 }
    let list = try outcome.get()
    await saveRecords()
    return list
  }

  private func take(_ file: URL, as id: UUID) throws -> BlocklistStatus.List {
    guard let download = fileURL(id, "download"), let kept = fileURL(id, "list") else { throw BlocklistProblem.missingFile }
    prepareFolder()
    // Read the way every system's Foundation has it: Linux's file attributes aren't always numbers that cast to NSNumber.
    let size = (try? file.resourceValues(forKeys: [.fileSizeKey]))?.fileSize.map(Int64.init)
    guard let size else { throw BlocklistProblem.missingFile }
    guard size <= BlocklistParser.largestFile else { throw BlocklistProblem.tooLarge }
    try? FileManager.default.removeItem(at: download)
    do { try FileManager.default.copyItem(at: file, to: download) } catch { throw BlocklistProblem.cantSave(error.localizedDescription) }
    defer { try? FileManager.default.removeItem(at: download) }
    let reading = try compile(id, from: download)
    try Self.replace(kept, with: download)
    var record = Record(id: id)
    record.entries = reading.entries
    record.skipped = reading.unreadable + reading.leftOut
    record.updated = Date()
    record.tried = record.updated
    state.withLock { state in
      state.records[id] = record
      state.imported.insert(id)
    }
    var list = BlocklistStatus.List(id: id)
    list.entries = record.entries
    list.updated = record.updated
    list.skipped = record.skipped
    return list
  }

  /// Loads one list from the web, and keeps it if it's whole. True if there's a new version.
  private func load(_ source: BlocklistSource, environment: Environment) async -> Bool {
    guard let url = source.url, let download = fileURL(source.id, "download"), let kept = fileURL(source.id, "list") else { return false }
    prepareFolder()
    state.withLock { _ = $0.updating.insert(source.id) }
    statusChanged()
    var record = state.withLock { $0.records[source.id] } ?? Record(id: source.id)
    let isSame = record.url == url.absoluteString && FileManager.default.fileExists(atPath: kept.path)
    var request = URLRequest(url: url)
    // Only what changed: most servers answer that nothing did, which costs nothing.
    if isSame {
      if let etag = record.etag { request.setValue(etag, forHTTPHeaderField: "If-None-Match") }
      if let modified = record.lastModified { request.setValue(modified, forHTTPHeaderField: "If-Modified-Since") }
    }
    record.tried = Date()
    var isNew = false
    do {
      let (data, response) = try await LimitedLoader.load(
        request, limit: Int(BlocklistParser.largestFile), timeout: 300, kind: .web, router: environment.router()
      ) { response in
        guard let http = response as? HTTPURLResponse else { return }
        guard http.statusCode == 200 || (http.statusCode == 304 && isSame) else { throw BlocklistProblem.server(http.statusCode) }
      }
      let http = response as? HTTPURLResponse
      if http?.statusCode != 304 {
        do { try data.write(to: download) } catch { throw BlocklistProblem.cantSave(error.localizedDescription) }
        defer { try? FileManager.default.removeItem(at: download) }
        let reading = try compile(source.id, from: download)
        try Self.replace(kept, with: download)
        record.entries = reading.entries
        record.skipped = reading.unreadable + reading.leftOut
        record.url = url.absoluteString
        record.etag = http?.value(forHTTPHeaderField: "ETag")
        record.lastModified = http?.value(forHTTPHeaderField: "Last-Modified")
        isNew = true
      }
      record.updated = Date()
      record.problem = nil
      let entries = record.entries ?? 0
      logger.info("Blocklist loaded: \(entries, privacy: .public) entries, \(isNew ? "new" : "unchanged", privacy: .public)")
    } catch {
      record.problem = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
      logger.notice("Blocklist not loaded: \(error.kindForLog, privacy: .public) \(record.problem ?? "", privacy: .private)")
    }
    state.withLock { state in
      state.records[source.id] = record
      state.updating.remove(source.id)
    }
    statusChanged()
    await saveRecords()
    return isNew
  }

  /// Reads a list, merges it and writes its table. Nothing is written unless the list could be read.
  @discardableResult
  private func compile(_ id: UUID, from file: URL) throws -> BlocklistReading {
    guard let table = fileURL(id, "table") else { throw BlocklistProblem.missingFile }
    var reading = try BlocklistParser.read(fileAt: file)
    reading.ranges.merge()
    do { try AddressTable.write(reading.ranges, entries: reading.entries, to: table) } catch {
      throw BlocklistProblem.cantSave(error.localizedDescription)
    }
    reading.ranges = AddressRanges()
    return reading
  }

  /// Makes one table of every list that's on, from their own tables, and uses it from now on. A list without a table gets
  /// one from its last good version, and files of lists that were removed go.
  private func rebuild() async {
    guard let folder else { return }
    let settings = state.withLock { $0.settings }
    // Nothing is made for someone who never chose a list.
    if !settings.lists.isEmpty { prepareFolder() }
    var tables: [(id: UUID, table: AddressTable)] = []
    for source in settings.enabledLists {
      guard let tableURL = fileURL(source.id, "table"), let kept = fileURL(source.id, "list") else { continue }
      if let table = try? AddressTable.open(tableURL) {
        tables.append((source.id, table))
        continue
      }
      var problem: String?
      if FileManager.default.fileExists(atPath: kept.path) {
        do {
          try compile(source.id, from: kept)
          tables.append((source.id, try AddressTable.open(tableURL)))
        } catch {
          problem = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        }
      } else if source.isImported {
        problem = BlocklistProblem.missingFile.errorDescription
      }
      if let problem { state.withLock { $0.records[source.id, default: Record(id: source.id)].problem = problem } }
    }
    let combined = combine(tables, in: folder)
    let kept = state.withLock { $0.imported }.union(settings.lists.map(\.id))
    removeLeftovers(keeping: kept, in: folder)
    state.withLock { state in
      state.table = combined
      state.isPreparing = false
      state.records = state.records.filter { id, _ in kept.contains(id) }
    }
    logger.info("Blocklists ready: \(combined?.ipv4Count ?? 0, privacy: .public) IPv4 and \(combined?.ipv6Count ?? 0, privacy: .public) IPv6 ranges")
    // What's on a list now closes, and whoever waited for the lists goes on.
    announceChange()
    statusChanged()
    await saveRecords()
  }

  /// One table, or the one they make together, which is kept until the lists change.
  private func combine(_ tables: [(id: UUID, table: AddressTable)], in folder: URL) -> AddressTable? {
    if tables.count <= 1 { return tables.first?.table }
    var crc = CRC64()
    for (id, table) in tables.sorted(by: { $0.id.uuidString < $1.id.uuidString }) { crc.update(Data("\(id.uuidString):\(table.checksum);".utf8)) }
    let url = folder.appending(path: "combined.table")
    if let existing = try? AddressTable.open(url), existing.fingerprint == crc.value { return existing }
    var all = AddressRanges()
    for (_, table) in tables { all.append(table.ranges()) }
    all.merge()
    let entries = tables.reduce(0) { $0 + $1.table.entries }
    do {
      try AddressTable.write(all, entries: entries, fingerprint: crc.value, to: url)
      return try AddressTable.open(url)
    } catch {
      logger.error("Couldn’t combine the blocklists: \(error.kindForLog, privacy: .public)")
      // The largest one alone is better than none.
      return tables.max { $0.table.count < $1.table.count }?.table
    }
  }

  private func removeLeftovers(keeping ids: Set<UUID>, in folder: URL) {
    guard let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else { return }
    for name in names {
      guard let dot = name.firstIndex(of: "."), let id = UUID(uuidString: String(name[..<dot])), !ids.contains(id) else { continue }
      try? FileManager.default.removeItem(at: folder.appending(path: name))
    }
  }

  private func saveRecords() async {
    let (records, database) = state.withLock { state in (Array(state.records.values), state.environment?.database) }
    guard let database, let data = try? JSONEncoder().encode(SavedRecords(lists: records)) else { return }
    try? await database.setValue(data, for: Self.recordsKey)
  }

  /// Puts the new version in place of the old one in one step.
  private static func replace(_ kept: URL, with new: URL) throws {
    let moved = kept.withUnsafeFileSystemRepresentation { target in
      new.withUnsafeFileSystemRepresentation { source in
        guard let source, let target else { return false }
        return rename(source, target) == 0
      }
    }
    guard moved else { throw BlocklistProblem.cantSave(NSError(domain: NSPOSIXErrorDomain, code: Int(errno)).localizedDescription) }
  }

  private static func keepOutOfBackups(_ folder: URL) {
    #if canImport(Darwin)
    var values = URLResourceValues()
    values.isExcludedFromBackup = true
    var folder = folder
    try? folder.setResourceValues(values)
    #endif
  }

  // MARK: Working

  /// Returns once every change of files asked for so far is done. For tests.
  func settled() async {
    let last = chain.withLock { $0 }
    await last?.value
  }

  /// Files change one after the other: loads, imports and new tables never meet.
  private func serially(_ job: @escaping @Sendable () async -> Void) {
    chain.withLock { last in
      let previous = last
      last = Task(priority: .utility) {
        await previous?.value
        await job()
      }
    }
  }

  /// Looks every few minutes whether a list is due and a ban ended, and loads what's due.
  private func restartLoop() {
    let task = Task(priority: .utility) { [weak self] in
      while !Task.isCancelled {
        guard let wait = await self?.tend() else { return }
        try? await Task.sleep(for: wait)
      }
    }
    loop.withLock { loop in
      loop?.cancel()
      loop = task
    }
  }

  /// One round of the loop: ended bans, lists that are due, and how long until the next round.
  private func tend() async -> Duration {
    sweepBans()
    await update(byHand: false)
    let next = state.withLock { state -> Date? in
      state.settings.enabledLists.compactMap { Self.due($0, state.records[$0.id], state.settings) }.min()
    }
    guard let next else { return Self.loopInterval }
    return min(Self.loopInterval, .seconds(max(next.timeIntervalSinceNow, 60)))
  }
}

/// The filter as an element of the session's policies (`TorrentSession.policy(for:filter:)`), in front of the route.
struct AddressFilterPolicy: NetworkPolicy {
  let filter: AddressFilter

  func decide(_ request: NetworkRequest) -> NetworkDecision { filter.decide(request) }
  func watch(_ changed: @escaping @Sendable () -> Void) { filter.watch(changed) }
}
