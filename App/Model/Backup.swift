import CloudStorage
import Foundation
import Observation
import OSLog
import TorrentEngine
#if os(iOS)
import UIKit
#endif

/// A copy of everything Swirl knows in one file, on every system: transfers with their progress, the library's totals and
/// history, the settings with the categories, their rules and the queue's plans and conditions, the feeds with their rules,
/// and, only in a backup with a password of its own, the cloud connections, the feeds' logins and the proxy's password. It
/// also moves transfers in from other apps (`scan`, `importTransfers`), out of Swirl (`export`), and rebuilds a damaged library
/// (`repair`).
///
/// - The file is the engine's (`TorrentSession.makeBackup`): scrypt and AES-256-GCM with a password, a SHA-256 hash of
///   every chunk without one, and a version, so that later versions open older backups.
/// - The app's parts are sections with a version each (`BackupPart`). Their contents are what the stores save, so each
///   store's own reading of older files applies to them.
/// - Restoring: `open(_:password:)` reads and checks the whole file and says what's in it, before anything changes.
///   `restore(_:choices:)` brings back the transfers and connections at once. Settings and feeds belong to stores that are
///   open, so they wait in the library's folder (`Restore`) until the app starts the next time, and `applyPending(in:)`
///   puts them in place before anything reads them. Android's bridge starts its engine again for that, the Mac can open
///   again, and an iPhone or iPad takes them the next time Swirl opens.
/// - Automatic copies: `AppSettings.backsUpAutomatically`, every `backupInterval` days when something changed, the last
///   `backupCopies` of them, in the app's own folder or `backupFolderPath`. A password for them is kept in the device's
///   encrypted store (`setAutomaticPassword`); with one, they're encrypted and have the connections' keys too.
@Observable
@MainActor
final class BackupStore {
  /// What's under way, for the screens.
  struct Work: Equatable {
    enum Kind: String, Equatable { case backup, automatic, opening, restore, scan, importing, export, repair }
    var kind: Kind
    var progress: BackupProgress?
  }

  /// One automatic copy.
  struct Copy: Identifiable, Hashable {
    var url: URL
    var date: Date
    var size: Int64
    var id: URL { url }
  }

  private(set) var work: Work?
  /// The automatic copies there are, the newest first.
  private(set) var copies: [Copy] = []
  /// Why the last automatic copy couldn't be made.
  private(set) var automaticProblem: String?
  /// Settings and feeds of a restore wait for the next start.
  private(set) var waitsForRestart = false
  private(set) var hasAutomaticPassword = false

  /// Android's own settings, which its app hands in for each backup.
  @ObservationIgnored var platformSettings: (() -> Data?)?

  @ObservationIgnored private let store: TorrentStore
  @ObservationIgnored private weak var feeds: FeedStore?
  /// The app's own folder, where the library and the stores' files are.
  @ObservationIgnored let library: URL
  @ObservationIgnored private let defaults: UserDefaults
  @ObservationIgnored private let passwordVault: SecretFile<String>
  @ObservationIgnored private var running: Task<Void, Never>?
  @ObservationIgnored private var schedule: Task<Void, Never>?
  @ObservationIgnored private let logger = Logger(subsystem: "Swirl", category: "Backup")

  init(store: TorrentStore, feeds: FeedStore?, library: URL, defaults: UserDefaults = .standard) {
    self.store = store
    self.feeds = feeds
    self.library = library
    self.defaults = defaults
    passwordVault = SecretFile(url: library.appending(path: "Backup Password.vault"))
    waitsForRestart = FileManager.default.fileExists(atPath: Self.pendingFolder(in: library).appending(path: Self.pendingName).path)
  }

  /// Looks at the copies there are, and makes automatic ones from now on.
  func start() {
    guard schedule == nil else { return }
    hasAutomaticPassword = FileManager.default.fileExists(atPath: library.appending(path: "Backup Password.vault").path)
    removeUnfinished()
    refreshCopies()
    schedule = Task { [weak self] in
      // Not while the app is busy starting.
      try? await Task.sleep(for: .seconds(90))
      while !Task.isCancelled {
        await self?.makeAutomaticCopyIfDue()
        try? await Task.sleep(for: .seconds(30 * 60))
      }
    }
  }

  func stop() {
    schedule?.cancel()
    schedule = nil
    running?.cancel()
  }

  /// Stops what's under way. A backup that's being written is left out; a restore keeps what it brought back so far.
  func cancel() { running?.cancel() }

  private var session: TorrentSession { store.session }
  private var settings: AppSettings { store.settings }

  /// The system's name, as backups say where they were made.
  static var system: String {
    #if os(macOS)
    "macOS"
    #elseif os(iOS)
    UIDevice.current.userInterfaceIdiom == .pad ? "iPadOS" : "iOS"
    #else
    "Android"
    #endif
  }

  private var about: BackupAbout {
    BackupAbout(system: Self.system, appVersion: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String)
  }

  /// Runs one task at a time, with its progress in `work`.
  private func perform<T: Sendable>(_ kind: Work.Kind, _ body: @escaping @MainActor (_ progress: @escaping @Sendable (BackupProgress) -> Void) async throws -> T)
    async throws -> T
  {
    guard work == nil else { throw BackupStoreError.busy }
    work = Work(kind: kind)
    defer {
      work = nil
      running = nil
    }
    let progress: @Sendable (BackupProgress) -> Void = { [weak self] value in
      Task { @MainActor [weak self] in
        if self?.work?.kind == kind { self?.work?.progress = value }
      }
    }
    let task = Task { @MainActor in try await body(progress) }
    running = Task { await withTaskCancellationHandler { _ = try? await task.value } onCancel: { task.cancel() } }
    return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
  }

  // MARK: Making a backup

  /// A new file in the temporary folder, for systems that hand the backup on afterwards, such as to the Files app.
  func temporaryURL() -> URL {
    FileManager.default.temporaryDirectory.appending(path: "\(Self.fileName(for: Date())).\(Self.fileExtension)", directoryHint: .notDirectory)
  }

  static let fileExtension = "swirlbackup"

  /// "Swirl Backup 2026-03-29 14-05-00", which sorts by its date.
  static func fileName(for date: Date) -> String { "Swirl Backup " + stamp.string(from: date) }

  /// Automatic copies have a name of their own, so that letting old ones go never takes a backup someone saved there.
  static let automaticPrefix = "Swirl Automatic Backup "

  private static var stamp: DateFormatter {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.timeZone = TimeZone(identifier: "UTC")
    formatter.dateFormat = "yyyy-MM-dd HH-mm-ss"
    return formatter
  }

  /// Writes everything into one file.
  /// - Parameter password: Encrypts all of it, and lets the connections' keys, the feeds' logins and the proxy's password in.
  ///   Without one they stay out.
  @discardableResult
  func backUp(to url: URL, password: String?) async throws -> BackupSummary {
    try await perform(.backup) { progress in try await self.write(to: url, password: password, progress: progress) }
  }

  private func write(to url: URL, password: String?, progress: @escaping @Sendable (BackupProgress) -> Void) async throws -> BackupSummary {
    let hasPassword = !(password ?? "").isEmpty
    let parts = await sections(withSecrets: hasPassword)
    return try await session.makeBackup(at: url, about: about, password: hasPassword ? password : nil, sections: parts, progress: progress)
  }

  /// The app's parts, as the stores have them now.
  private func sections(withSecrets: Bool) async -> [BackupSection] {
    var sections: [BackupSection] = []
    if let data = Self.encode(Self.settingsValues(in: defaults)) { sections.append(BackupSection(name: BackupPart.settings, data: data)) }
    if let platform = platformPart() { sections.append(BackupSection(name: BackupPart.platform, data: platform)) }
    var files: [String: Data] = [:]
    for name in BackupPart.storeFiles {
      let url = library.appending(path: name, directoryHint: .notDirectory)
      if let data = try? Data(contentsOf: url, options: .mappedIfSafe), data.count <= 64 << 20 { files[name] = data }
    }
    if let data = Self.encode(files) { sections.append(BackupSection(name: BackupPart.files, data: data)) }
    let web = await store.web?.backup(withSecrets: withSecrets)
    if let data = web?.downloads { sections.append(BackupSection(name: BackupPart.webDownloads, data: data)) }
    if withSecrets, let data = web?.signIns { sections.append(BackupSection(name: BackupPart.webSignIns, data: data)) }
    guard withSecrets else { return sections }
    if let cloud = store.cloud {
      await cloud.load()
      if !cloud.accounts.isEmpty, let data = try? JSONEncoder().encode(cloud.accounts) { sections.append(BackupSection(name: BackupPart.connections, data: data)) }
    }
    let logins = library.appending(path: BackupPart.feedLoginsFile)
    let saved = await Task.detached { (try? SecretFile<[String: FeedLogin]>(url: logins).load()) ?? nil }.value
    if let saved, !saved.isEmpty, let data = try? JSONEncoder().encode(saved) { sections.append(BackupSection(name: BackupPart.feedLogins, data: data)) }
    let proxies = library.appending(path: BackupPart.proxyPasswordsFile)
    let passwords = await Task.detached { (try? SecretFile<[String: String]>(url: proxies).load()) ?? nil }.value
    if let passwords, !passwords.isEmpty, let data = try? JSONEncoder().encode(passwords) {
      sections.append(BackupSection(name: BackupPart.proxyPasswords, data: data))
    }
    return sections
  }

  /// What only this kind of device has: an iPhone's and iPad's own settings, or what Android's app hands in.
  private func platformPart() -> Data? {
    #if os(iOS)
    var values: [String: Any] = [:]
    for key in BackupPart.phoneKeys { if let value = UserDefaults.standard.object(forKey: key) { values[key] = value } }
    return Self.encode(["system": "iOS", "values": values])
    #elseif os(macOS)
    return nil
    #else
    return platformSettings?().flatMap { Self.encode(["system": "Android", "data": $0]) }
    #endif
  }

  /// The values that `AppSettings` reads, as they're saved now. They're found by watching it read them, so that a setting
  /// that's added later comes along without anyone remembering to add it here.
  static func settingsValues(in defaults: UserDefaults) -> [String: Any] {
    var values: [String: Any] = [:]
    for key in settingsKeys(of: defaults) where !BackupPart.deviceOnly.contains(key) {
      if let value = defaults.object(forKey: key) { values[key] = value }
    }
    return values
  }

  static func settingsKeys(of defaults: UserDefaults) -> [String] {
    guard let watcher = ReadingDefaults(base: defaults) else { return [] }
    _ = AppSettings(defaults: watcher)
    var seen = Set<String>()
    return watcher.keys.filter { seen.insert($0).inserted }
  }

  /// A property list, which keeps numbers, flags, dates and data apart. What can't be one is left out.
  static func encode(_ value: [String: Any]) -> Data? {
    if let data = try? PropertyListSerialization.data(fromPropertyList: value, format: .binary, options: 0) { return data }
    var good: [String: Any] = [:]
    for (key, item) in value where (try? PropertyListSerialization.data(fromPropertyList: [key: item], format: .binary, options: 0)) != nil {
      good[key] = item
    }
    return try? PropertyListSerialization.data(fromPropertyList: good, format: .binary, options: 0)
  }

  nonisolated static func decode(_ data: Data?) -> [String: Any]? {
    guard let data, data.count <= 64 << 20 else { return nil }
    return (try? PropertyListSerialization.propertyList(from: data, options: [], format: nil)) as? [String: Any]
  }

  // MARK: Automatic copies

  /// Where automatic copies go: the chosen folder, or the app's own.
  var automaticFolder: URL {
    let path = settings.backupFolderPath
    return path.isEmpty ? library.appending(path: "Backups", directoryHint: .isDirectory) : URL(filePath: path, directoryHint: .isDirectory)
  }

  /// Makes a copy when it's time and something changed since the last one.
  func makeAutomaticCopyIfDue() async {
    guard settings.backsUpAutomatically, work == nil else { return }
    let last = defaults.object(forKey: "lastAutomaticBackup") as? Double ?? 0
    guard Date().timeIntervalSince1970 - last >= Double(max(settings.backupInterval, 1)) * 86_400 - 600 else { return }
    let fingerprint = await changeFingerprint()
    if fingerprint == defaults.string(forKey: "automaticBackupFingerprint"), copies.contains(where: { FileManager.default.fileExists(atPath: $0.url.path) }) {
      defaults.set(Date().timeIntervalSince1970, forKey: "lastAutomaticBackup")
      return
    }
    do {
      try await makeAutomaticCopy()
      defaults.set(fingerprint, forKey: "automaticBackupFingerprint")
    } catch {
      automaticProblem = error.localizedDescription
      logger.error("No automatic backup: \(error.kindForLog, privacy: .public) \(error.localizedDescription, privacy: .private)")
    }
  }

  /// Makes an automatic copy now, and lets the oldest ones go.
  @discardableResult
  func makeAutomaticCopy() async throws -> Copy {
    try await perform(.automatic) { progress in
      let folder = self.automaticFolder
      let url = folder.appending(path: "\(Self.automaticPrefix)\(Self.stamp.string(from: Date())).\(Self.fileExtension)", directoryHint: .notDirectory)
      let password = await self.automaticPassword()
      // Without its password, a copy would leave the connections out, and not be encrypted as the person asked.
      if self.hasAutomaticPassword, password == nil { throw BackupStoreError.passwordUnreadable }
      // A folder the person chose isn't made again when it's gone, such as on a disk that isn't there now.
      if self.settings.backupFolderPath.isEmpty { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
      let summary = try await self.write(to: url, password: password, progress: progress)
      #if os(iOS)
      // Not in the device's own backup: the library stays out of it unless the person chose otherwise on the Privacy page,
      // and then it's there already.
      var values = URLResourceValues()
      values.isExcludedFromBackup = true
      var excluded = url
      try? excluded.setResourceValues(values)
      #endif
      self.defaults.set(Date().timeIntervalSince1970, forKey: "lastAutomaticBackup")
      self.automaticProblem = nil
      self.prune()
      return Copy(url: summary.url, date: Date(), size: summary.bytes)
    }
  }

  /// Changes when anything that a backup keeps changes, apart from how far transfers got.
  private func changeFingerprint() async -> String {
    var parts = [await session.libraryFingerprint()]
    if let settings = Self.encode(Self.settingsValues(in: defaults)) { parts.append(Hashing.sha256(settings).hexString) }
    for name in BackupPart.storeFiles {
      if let data = try? Data(contentsOf: library.appending(path: name), options: .mappedIfSafe) { parts.append(Hashing.sha256(data).hexString) }
    }
    return Hashing.sha256(Data(parts.joined(separator: "|").utf8)).hexString
  }

  /// The automatic copies in their folder, the newest first. Only files with their own kind of name count, so nothing else
  /// in a chosen folder is ever touched.
  func refreshCopies() {
    let folder = automaticFolder
    let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
    copies = names.filter { Self.isAutomaticName($0) }.sorted(by: >).compactMap { name in
      let url = folder.appending(path: name, directoryHint: .notDirectory)
      guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path) else { return nil }
      return Copy(url: url, date: Self.date(of: name) ?? (attributes[.modificationDate] as? Date ?? .distantPast), size: (attributes[.size] as? NSNumber)?.int64Value ?? 0)
    }
  }

  static func isAutomaticName(_ name: String) -> Bool {
    name.hasPrefix(automaticPrefix) && name.hasSuffix(".\(fileExtension)") && date(of: name) != nil
  }

  static func date(of name: String) -> Date? {
    guard name.hasPrefix(automaticPrefix), name.hasSuffix(".\(fileExtension)") else { return nil }
    return stamp.date(from: String(name.dropFirst(automaticPrefix.count).dropLast(fileExtension.count + 1)))
  }

  private func prune() {
    refreshCopies()
    let keep = min(max(settings.backupCopies, 1), 50)
    for copy in copies.dropFirst(keep) { try? FileManager.default.removeItem(at: copy.url) }
    refreshCopies()
  }

  /// What a copy that was cut short left behind, such as when the app was ended while it wrote one.
  private func removeUnfinished() {
    let folder = automaticFolder
    for name in (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [] where name.hasPrefix(".\(Self.automaticPrefix)") && name.hasSuffix(".partial") {
      try? FileManager.default.removeItem(at: folder.appending(path: name, directoryHint: .notDirectory))
    }
  }

  /// Keeps a password for automatic copies in the device's encrypted store, or forgets it with nil.
  func setAutomaticPassword(_ password: String?) async throws {
    let vault = passwordVault
    if let password, !password.isEmpty {
      try await Task.detached { try vault.save(password) }.value
    } else {
      try await Task.detached { try vault.delete() }.value
    }
    hasAutomaticPassword = !(password ?? "").isEmpty
    defaults.removeObject(forKey: "automaticBackupFingerprint")
  }

  private func automaticPassword() async -> String? {
    guard hasAutomaticPassword else { return nil }
    let vault = passwordVault
    return await Task.detached { (try? vault.load()) ?? nil }.value
  }

  // MARK: Opening a backup

  /// Reads a backup from its start to its end and checks every part. Nothing is changed.
  func open(_ url: URL, password: String?) async throws -> BackupPreview {
    try await perform(.opening) { progress in
      let scoped = url.startAccessingSecurityScopedResource()
      defer { if scoped { url.stopAccessingSecurityScopedResource() } }
      progress(BackupProgress(stage: .preparing))
      let reader = try await Task.detached(priority: .userInitiated) { try BackupReader(url: url, password: password) }.value
      let inspection = try await TorrentSession.inspectBackup(reader, progress: progress)
      return self.preview(of: inspection, url: url)
    }
  }

  private func preview(of inspection: BackupInspection, url: URL) -> BackupPreview {
    let values = Self.decode(inspection.section(BackupPart.settings)) ?? [:]
    let files = Self.decode(inspection.section(BackupPart.files)) ?? [:]
    let connections = inspection.section(BackupPart.connections).flatMap { try? JSONDecoder().decode([CloudAccount].self, from: $0) } ?? []
    let categories = (values["categorySettings"] as? Data).flatMap { try? JSONDecoder().decode(CategorySettings.self, from: $0) }
    var feedCount = 0
    if let data = files["Feeds.json"] as? Data, let archive = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
      feedCount = (archive["feeds"] as? [Any])?.count ?? 0
    }
    var ruleCount = 0
    if let data = files["Feed Rules.json"] as? Data, let archive = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
      ruleCount = (archive["rules"] as? [Any])?.count ?? 0
    }
    // The connections that its transfers, its categories and its usual place name.
    var named = inspection.accounts
    func note(_ text: String?) {
      guard let text, let account = text.split(separator: "/", maxSplits: 1).first.map(String.init), UUID(uuidString: account) != nil, !named.contains(account) else { return }
      named.append(account)
    }
    if let data = values["downloadCloud"] as? Data, let location = try? JSONDecoder().decode(CloudLocation?.self, from: data) { note(location.text) }
    for category in categories?.categories ?? [] {
      note(category.place?.cloud)
      note(category.afterwards.copyToCloud)
    }
    let accounts = named.map { id -> BackupPreview.Account in
      let here = store.cloud?.account(UUID(uuidString: id))
      let along = connections.first { $0.id.uuidString == id }
      return BackupPreview.Account(id: id, name: along?.name ?? here?.name, provider: (along ?? here)?.provider, isHere: here != nil, comesAlong: along != nil)
    }
    var folders = inspection.folders
    if let path = values["downloadFolderPath"] as? String, !folders.contains(path) { folders.append(path) }
    // The folder for unfinished downloads is the other device's too.
    if let data = values["diskSettings"] as? Data, let path = (try? JSONDecoder().decode(DiskSettings.self, from: data))?.unfinishedFolder, !folders.contains(path) {
      folders.append(path)
    }
    for category in categories?.categories ?? [] {
      var paths = [category.place?.folder, category.unfinishedFolder].compactMap { $0 }
      if case .folder(let path)? = category.afterwards.unpack { paths.append(path) }
      for path in paths where !folders.contains(path) { folders.append(path) }
    }
    let suggestions = FolderMap.suggestions(for: folders, downloads: settings.downloadFolder, sourceDownloads: inspection.downloadFolder ?? values["downloadFolderPath"] as? String)
    return BackupPreview(
      url: url, about: inspection.about, transfers: inspection.transfers, folders: folders, suggestions: suggestions, accounts: accounts,
      connections: connections.map { BackupPreview.Connection(id: $0.id, name: $0.name, provider: $0.provider) },
      hasSettings: !values.isEmpty, categoryCount: categories?.categories.count ?? 0, feedCount: feedCount, ruleCount: ruleCount,
      hasFeedLogins: inspection.section(BackupPart.feedLogins) != nil, hasProxyPassword: inspection.section(BackupPart.proxyPasswords) != nil,
      inspection: inspection)
  }

  // MARK: Restoring

  /// Brings a backup back: its transfers and connections at once, its settings and feeds when the app starts next.
  func restore(_ preview: BackupPreview, choices: RestoreChoices) async throws -> RestoreSummary {
    try await perform(.restore) { progress in try await self.bringBack(preview, choices, progress) }
  }

  private func bringBack(_ preview: BackupPreview, _ choices: RestoreChoices, _ progress: @escaping @Sendable (BackupProgress) -> Void) async throws
    -> RestoreSummary
  {
    var summary = RestoreSummary()
    let inspection = preview.inspection
    // The file is read again from its start, after the sandbox's access from `open` ended.
    let scoped = preview.url.startAccessingSecurityScopedResource()
    defer { if scoped { preview.url.stopAccessingSecurityScopedResource() } }
    if choices.connections, let cloud = store.cloud, let data = inspection.section(BackupPart.connections),
      let connections = try? JSONDecoder().decode([CloudAccount].self, from: data)
    {
      let added = try await cloud.restore(Array(connections.prefix(200)))
      summary.connections = added.count
      for account in added { store.connectionChanged(account.id) }
    }
    var accounts = choices.accounts
    for account in preview.accounts where accounts[account.id] == nil {
      // A connection that's here now, also one that just came, keeps its transfers. Others wait for it.
      if store.cloud?.account(UUID(uuidString: account.id)) != nil { accounts[account.id] = account.id }
    }
    let fallback = (choices.fallbackFolder ?? settings.downloadFolder).path
    // From afar, every folder of its transfers goes to one inside the allowed folders (Backup+FromAfar.swift).
    let folders = try choices.inside.map { try Self.confined(choices.folders, for: inspection.folders, fallback: fallback, inside: $0) } ?? choices.folders
    if choices.transfers {
      var options = RestoreOptions()
      options.folders = folders
      options.fallbackFolder = fallback
      options.accounts = accounts
      options.only = choices.only
      options.replacesExisting = choices.replacesExisting
      options.check = choices.check
      summary.transfers = try await session.restoreBackup(inspection, options: options, progress: progress)
    }
    if choices.transfers, let web = store.web, let data = inspection.section(BackupPart.webDownloads) {
      let signIns = choices.connections ? inspection.section(BackupPart.webSignIns) : nil
      summary.webDownloads = await web.restore(backup: data, signIns: signIns, map: FolderMap(folders), accounts: accounts, inside: choices.inside)
    }
    var pending = Pending()
    if choices.settings, let values = Self.decode(inspection.section(BackupPart.settings)) {
      pending.settings = Self.restorable(
        values, keys: Set(Self.settingsKeys(of: defaults)), map: FolderMap(folders), accounts: accounts, inside: choices.inside)
    }
    #if os(iOS)
    if choices.settings, let platform = Self.decode(inspection.section(BackupPart.platform)) {
      if platform["system"] as? String == "iOS", let values = platform["values"] as? [String: Any] {
        for key in BackupPart.phoneKeys { if let value = values[key] { pending.settings[key] = value } }
      }
    }
    #elseif os(Android)
    if choices.settings, let platform = Self.decode(inspection.section(BackupPart.platform)) {
      if platform["system"] as? String == "Android" { summary.platform = platform["data"] as? Data }
    }
    #endif
    if choices.feeds, let files = Self.decode(inspection.section(BackupPart.files)) {
      for name in BackupPart.storeFiles { if let data = files[name] as? Data { pending.files[name] = data } }
      // From afar, a rule's place outside the allowed folders is left out (Backup+FromAfar.swift).
      if let inside = choices.inside, let rules = pending.files["Feed Rules.json"] { pending.files["Feed Rules.json"] = Self.confinedRules(rules, inside: inside) }
    }
    if choices.feeds, choices.connections, let data = inspection.section(BackupPart.feedLogins),
      let logins = try? JSONDecoder().decode([String: FeedLogin].self, from: data)
    {
      pending.logins = logins
    }
    if choices.settings, choices.connections, let data = inspection.section(BackupPart.proxyPasswords),
      let passwords = try? JSONDecoder().decode([String: String].self, from: data), !passwords.isEmpty
    {
      pending.proxyPasswords = passwords
    }
    if !pending.isEmpty {
      try await stage(pending)
      waitsForRestart = true
      summary.needsRestart = true
    }
    return summary
  }

  /// Only keys that this version's settings read, and folders and connections as they are on this device.
  static func restorable(_ values: [String: Any], keys: Set<String>, map: FolderMap, accounts: [String: String], inside: Inside? = nil) -> [String: Any] {
    var result: [String: Any] = [:]
    func folder(_ path: String) -> String? {
      let mapped = map.map(path) ?? path
      var isFolder: ObjCBool = false
      guard !FolderMap.isWindowsPath(mapped), FileManager.default.fileExists(atPath: mapped, isDirectory: &isFolder), isFolder.boolValue else { return nil }
      // From afar, only inside the allowed folders (Backup+FromAfar.swift).
      guard let inside else { return mapped }
      return inside(mapped)
    }
    func cloud(_ text: String) -> String? {
      let parts = text.split(separator: "/", maxSplits: 1).map(String.init)
      guard let account = parts.first, let choice = accounts[account], !choice.isEmpty else { return nil }
      return parts.count > 1 ? "\(choice)/\(parts[1])" : choice
    }
    for (key, value) in values where keys.contains(key) && !BackupPart.deviceOnly.contains(key) {
      switch key {
      case "downloadFolderPath":
        if let path = value as? String, let here = folder(path) { result[key] = here }
      case "backupFolderPath":
        if let path = value as? String { result[key] = path.isEmpty ? "" : (folder(path) ?? "") }
      case "downloadCloud":
        guard let data = value as? Data, let location = (try? JSONDecoder().decode(CloudLocation?.self, from: data)) ?? nil else { continue }
        if let text = cloud(location.text), let moved = CloudLocation(text: text), let encoded = try? JSONEncoder().encode(moved) { result[key] = encoded }
      case "categorySettings":
        guard let data = value as? Data, var categories = try? JSONDecoder().decode(CategorySettings.self, from: data) else { continue }
        for index in categories.categories.indices {
          var category = categories.categories[index]
          switch category.place {
          case .folder(let path)?: category.place = folder(path).map { .folder($0) }
          case .cloud(let text)?: category.place = cloud(text).map { .cloud($0) }
          case nil: break
          }
          category.unfinishedFolder = category.unfinishedFolder.flatMap(folder)
          if case .folder(let path)? = category.afterwards.unpack { category.afterwards.unpack = folder(path).map { UnpackPlace.folder($0) } ?? UnpackPlace.besideArchive }
          category.afterwards.copyToCloud = category.afterwards.copyToCloud.flatMap(cloud)
          categories.categories[index] = category
        }
        if let encoded = try? JSONEncoder().encode(categories.tidied) { result[key] = encoded }
      case "diskSettings":
        // The folder for unfinished downloads only comes along where it is on this device. Without it they stay in their own.
        guard let data = value as? Data, var disk = try? JSONDecoder().decode(DiskSettings.self, from: data) else { continue }
        disk.unfinishedFolder = disk.unfinishedFolder.flatMap(folder)
        if let encoded = try? JSONEncoder().encode(disk.tidied) { result[key] = encoded }
      case "watchedFolderSettings":
        // Only folders that this kind of device can open, with their places as they are here. One that isn't here says so,
        // and can be chosen again.
        guard let data = value as? Data, var watched = try? JSONDecoder().decode(WatchedFolderSettings.self, from: data) else { continue }
        watched.folders = watched.folders.compactMap { WatchedFolderStore.restored($0, map: folder) }.filter { kept in inside.map { isInside(kept, $0) } ?? true }
        if let encoded = try? JSONEncoder().encode(watched.tidied) { result[key] = encoded }
      default: result[key] = value
      }
    }
    return result
  }

  // MARK: Waiting for the next start

  /// What a restore keeps for the next start.
  struct Pending {
    var settings: [String: Any] = [:]
    var files: [String: Data] = [:]
    var logins: [String: FeedLogin]?
    var proxyPasswords: [String: String]?
    var isEmpty: Bool { settings.isEmpty && files.isEmpty && logins == nil && proxyPasswords == nil }
  }

  nonisolated static let pendingName = "Restore.plist"
  /// The values of the settings that a restore replaced, in the library's folder. It has the form of `pendingName`, so that
  /// put into the "Restore" folder under that name, it brings them back at the next start.
  nonisolated static let settingsCopyName = "Settings.before-restore.plist"
  nonisolated static func pendingFolder(in library: URL) -> URL { library.appending(path: "Restore", directoryHint: .isDirectory) }

  private func stage(_ pending: Pending) async throws {
    let folder = Self.pendingFolder(in: library)
    var plist: [String: Any] = ["version": 1, "created": Date()]
    if !pending.settings.isEmpty { plist["settings"] = pending.settings }
    if !pending.files.isEmpty { plist["files"] = pending.files }
    guard let data = Self.encode(plist) else { throw BackupError.io(String(localized: "The folder can’t be written to.")) }
    let logins = pending.logins, passwords = pending.proxyPasswords
    try await Task.detached {
      // What an earlier restore left for the next start gives way to this one, so that the two are never mixed.
      try? FileManager.default.removeItem(at: folder)
      try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
      // The logins and passwords wait encrypted with this device's keys, like the stores' own.
      if let logins { try SecretFile<[String: FeedLogin]>(url: folder.appending(path: BackupPart.feedLoginsFile)).save(logins) }
      if let passwords { try SecretFile<[String: String]>(url: folder.appending(path: BackupPart.proxyPasswordsFile)).save(passwords) }
      try data.write(to: folder.appending(path: Self.pendingName), options: .atomic)
    }.value
  }

  /// Puts what a restore kept for the next start in place: the settings into `defaults`, and the stores' files into the
  /// library's folder, with what they replace kept beside them: the files as "….before-restore.json", the settings' values in
  /// `settingsCopyName`. Call it first thing when the app starts, before the settings or any store are made. Something that
  /// can't be read is put aside, and nothing else changes.
  nonisolated static func applyPending(in library: URL, defaults: UserDefaults = .standard) {
    let folder = pendingFolder(in: library)
    let url = folder.appending(path: pendingName)
    let files = FileManager.default
    guard files.fileExists(atPath: folder.path) else { return }
    defer { try? files.removeItem(at: folder) }
    guard let data = try? Data(contentsOf: url), let plist = decode(data), plist["version"] as? Int == 1 else {
      try? files.moveItem(at: folder, to: library.appending(path: "Restore.damaged-\(Int(Date().timeIntervalSince1970))"))
      return
    }
    let settings = plist["settings"] as? [String: Any] ?? [:]
    // The values they replace are kept first, like the stores' files. Keys that have none here replace nothing.
    var replaced: [String: Any] = [:]
    for key in settings.keys { if let value = defaults.object(forKey: key) { replaced[key] = value } }
    let copy: [String: Any] = ["version": 1, "created": Date(), "settings": replaced]
    if !replaced.isEmpty, let kept = try? PropertyListSerialization.data(fromPropertyList: copy, format: .binary, options: 0) {
      try? kept.write(to: library.appending(path: settingsCopyName, directoryHint: .notDirectory), options: .atomic)
    }
    for (key, value) in settings { defaults.set(value, forKey: key) }
    for (name, contents) in plist["files"] as? [String: Data] ?? [:] where BackupPart.storeFiles.contains(name) {
      let target = library.appending(path: name, directoryHint: .notDirectory)
      let before = library.appending(path: "\((name as NSString).deletingPathExtension).before-restore.\((name as NSString).pathExtension)")
      if files.fileExists(atPath: target.path) {
        try? files.removeItem(at: before)
        try? files.copyItem(at: target, to: before)
      }
      try? contents.write(to: target, options: .atomic)
    }
    merge([String: FeedLogin].self, BackupPart.feedLoginsFile, from: folder, into: library)
    merge([String: String].self, BackupPart.proxyPasswordsFile, from: folder, into: library)
  }

  /// Adds what waits in `folder` to the device's encrypted store of the same name. Where both have a value, the backup's wins.
  nonisolated private static func merge<Value: Codable>(_ type: [String: Value].Type, _ name: String, from folder: URL, into library: URL) {
    let waiting = folder.appending(path: name)
    guard FileManager.default.fileExists(atPath: waiting.path), let restored = (try? SecretFile<[String: Value]>(url: waiting).load()) ?? nil else { return }
    let vault = SecretFile<[String: Value]>(url: library.appending(path: name))
    var all: [String: Value]
    do { all = try vault.load() ?? [:] } catch {
      vault.setAside()
      all = [:]
    }
    all.merge(restored) { _, new in new }
    try? vault.save(all)
  }

  // MARK: Other apps

  /// Reads another app's list from its folder, or the folder that has it. Nothing there changes.
  func scan(_ client: TorrentClient, at folder: URL) async throws -> ImportScan {
    try await perform(.scan) { progress in
      progress(BackupProgress(stage: .reading))
      let scoped = folder.startAccessingSecurityScopedResource()
      defer { if scoped { folder.stopAccessingSecurityScopedResource() } }
      return try await TorrentSession.scanImport(client, at: folder)
    }
  }

  /// Where the other app's folders probably are on this device.
  func suggestedFolders(for scan: ImportScan) -> [FolderMapping] {
    FolderMap.suggestions(for: scan.folders, downloads: settings.downloadFolder)
  }

  func preview(_ scan: ImportScan, options: ImportOptions) async -> [ImportPreviewItem] {
    var options = options
    if options.fallbackFolder == nil { options.fallbackFolder = settings.downloadFolder.path }
    return await session.previewImport(scan, options: options)
  }

  /// Makes Swirl categories of the other app's that don't have one of the same name yet, and says which ones they are.
  func makeCategories(_ names: [String]) -> [String: String] {
    var result: [String: String] = [:]
    for name in names.prefix(CategorySettings.maximumCategories) where !name.trimmingCharacters(in: .whitespaces).isEmpty {
      result[name] = (store.categories.category(named: name) ?? store.categories.add(named: name)).id
    }
    return result
  }

  func importTransfers(_ scan: ImportScan, options: ImportOptions) async throws -> RestoreReport {
    try await perform(.importing) { progress in
      var options = options
      if options.fallbackFolder == nil { options.fallbackFolder = self.settings.downloadFolder.path }
      return await self.session.importTransfers(scan, options: options, progress: progress)
    }
  }

  // MARK: Moving out and repairing

  /// Every transfer's torrent file, a list of their links, and a list for a spreadsheet, in a new folder inside `folder`.
  func export(_ ids: [TorrentID]? = nil, to folder: URL) async throws -> ExportReport {
    try await perform(.export) { progress in
      let scoped = folder.startAccessingSecurityScopedResource()
      defer { if scoped { folder.stopAccessingSecurityScopedResource() } }
      return try await self.session.exportTransfers(ids, to: folder, progress: progress)
    }
  }

  /// Whether the library can be read and saved.
  func libraryIsHealthy() async -> Bool { await session.libraryIsHealthy() }

  /// Rebuilds the library from what's left of it, the newest automatic copies, and torrent files in these folders, whose
  /// files are looked for in `dataFolders` and the usual download folder.
  func repair(torrentFolders: [URL] = [], dataFolders: [URL] = []) async throws -> RepairReport {
    try await perform(.repair) { progress in
      // Only for as long as the repair reads them, as for the files and folders the others get.
      let opened = Set(torrentFolders + dataFolders).filter { $0.startAccessingSecurityScopedResource() }
      defer { for url in opened { url.stopAccessingSecurityScopedResource() } }
      var sources = RepairSources()
      sources.torrentFolders = torrentFolders
      sources.dataFolders = dataFolders
      self.refreshCopies()
      let password = await self.automaticPassword()
      for copy in self.copies.prefix(3) {
        guard let reader = try? await Task.detached(priority: .userInitiated, operation: { try BackupReader(url: copy.url, password: password) }).value,
          let inspection = try? await TorrentSession.inspectBackup(reader)
        else { continue }
        sources.backups.append(inspection)
      }
      return try await self.session.repairLibrary(sources, progress: progress)
    }
  }
}

/// A backup that was read and checked, and what's in it.
struct BackupPreview: Identifiable, Sendable {
  struct Account: Sendable, Hashable, Identifiable {
    var id: String
    var name: String?
    var provider: CloudProvider?
    /// This device has a connection with the same ID, such as the one that made the backup.
    var isHere: Bool
    /// The backup has it, with its keys.
    var comesAlong: Bool
  }

  /// A connection in the backup, without its keys.
  struct Connection: Sendable, Hashable, Identifiable {
    var id: UUID
    var name: String
    var provider: CloudProvider
  }

  let id = UUID()
  let url: URL
  let about: BackupAbout
  let transfers: [BackupTransferSummary]
  /// Every folder that its transfers, settings and categories name, as the other device wrote them.
  let folders: [String]
  /// Where those folders probably are here.
  let suggestions: [FolderMapping]
  /// The cloud connections that its transfers, categories and usual place name.
  let accounts: [Account]
  let connections: [Connection]
  let hasSettings: Bool
  let categoryCount: Int
  let feedCount: Int
  let ruleCount: Int
  let hasFeedLogins: Bool
  let hasProxyPassword: Bool
  let inspection: BackupInspection
}

/// What a restore brings back, and where to.
struct RestoreChoices: Sendable {
  var transfers = true
  /// With the categories, their rules and the queue's plans, and what only this kind of device has.
  var settings = true
  /// With their rules.
  var feeds = true
  /// The connections' keys, the feeds' logins and the proxy's password, when the backup has them.
  var connections = true
  var folders: [FolderMapping] = []
  /// For transfers whose folder isn't here and isn't mapped. Nil is the usual download folder.
  var fallbackFolder: URL?
  /// The backup's connections by their IDs, and the ones they are here; "" saves on this device instead.
  var accounts: [String: String] = [:]
  var only: Set<TorrentID>?
  var replacesExisting = false
  var check: ImportCheck = .quick
  /// From another device: where a path is inside the folders it may name, and nil outside them (Backup+FromAfar.swift).
  var inside: BackupStore.Inside?
}

struct RestoreSummary: Sendable {
  var transfers: RestoreReport?
  /// Connections that came along.
  var connections = 0
  /// Web downloads that came back.
  var webDownloads = 0
  /// Settings and feeds wait for the next start.
  var needsRestart = false
  /// Android's own settings, which its app puts back.
  var platform: Data?
}

enum BackupStoreError: Error, LocalizedError {
  case busy
  /// The password for automatic copies was saved, but this device's encrypted store can't open it now.
  case passwordUnreadable

  var errorDescription: String? {
    switch self {
    case .busy: String(localized: "Something else with backups is under way. Try again when it’s done.")
    case .passwordUnreadable: String(localized: "The password for automatic backups can’t be read on this device. Set it again in the settings for backups.")
    }
  }
}

/// The app's parts of a backup, each with its version. A later version that changes one gives it a new number, and still
/// reads the old one.
enum BackupPart {
  /// The values that `AppSettings` reads, as a property list: the categories and their rules (`categorySettings`) and the
  /// queue's plans and conditions (`queueRules`) are among them.
  static let settings = "settings.1"
  /// What only one kind of device has: PhoneSettings on an iPhone and iPad, and what Android's app keeps itself.
  static let platform = "platform.1"
  /// The stores' own files, by their names, as a property list.
  static let files = "files.1"
  static let connections = "secrets.cloud.1"
  static let feedLogins = "secrets.feeds.1"
  /// The proxy's password, by the proxy's ID, which comes back with the settings.
  static let proxyPasswords = "secrets.route.1"
  /// Web downloads (`WebDownloadBackup`), which come back with the transfers, and their sign-ins.
  static let webDownloads = "web.1"
  static let webSignIns = "secrets.web.1"

  /// The stores' files that a backup keeps: the feeds with their items, the feeds' rules with what they downloaded, and what
  /// the watched folders took in, so that nothing in them is added twice after a restore.
  static let storeFiles: [String] = ["Feeds.json", "Feed Rules.json", WatchMemory.fileName]
  static let feedLoginsFile = "Feed Logins.vault"
  static let proxyPasswordsFile = "Proxy Passwords.vault"

  /// What belongs to the device and stays: whether the person was told why Swirl uses the local network, and what the
  /// speed schedule did a moment ago.
  static let deviceOnly: Set<String> = ["localNetworkRequested", "altSpeedsFromSchedule", "keepsWorkingInBackground"]

  #if os(iOS)
  /// PhoneSettings, by their keys.
  static let phoneKeys = [
    "usesMobileData", "pausesOnLowBattery", "continuesInBackground", "keepsScreenOn", "showsBadge", "haptics", "hapticStrength", "hapticKinds", "swipeRight",
    "swipeLeft", "leftHanded", "firstTab", "greets", "transferSort", "transferSortDescending",
  ]
  #endif
}

/// Reads settings like any `UserDefaults`, and notes every key that's asked for. Writing does nothing.
private final class ReadingDefaults: UserDefaults {
  private let base: UserDefaults
  /// Behind a lock, as `UserDefaults` may be read from any thread.
  private let noted = Locked<[String]>([])

  var keys: [String] { noted.withLock { $0 } }

  init?(base: UserDefaults) {
    self.base = base
    super.init(suiteName: "app.swirl.backup.reading")
  }

  private func note(_ key: String) { noted.withLock { $0.append(key) } }

  override func object(forKey defaultName: String) -> Any? {
    note(defaultName)
    return base.object(forKey: defaultName)
  }

  override func string(forKey defaultName: String) -> String? {
    note(defaultName)
    return base.string(forKey: defaultName)
  }

  override func array(forKey defaultName: String) -> [Any]? {
    note(defaultName)
    return base.array(forKey: defaultName)
  }

  override func dictionary(forKey defaultName: String) -> [String: Any]? {
    note(defaultName)
    return base.dictionary(forKey: defaultName)
  }

  override func data(forKey defaultName: String) -> Data? {
    note(defaultName)
    return base.data(forKey: defaultName)
  }

  override func stringArray(forKey defaultName: String) -> [String]? {
    note(defaultName)
    return base.stringArray(forKey: defaultName)
  }

  override func integer(forKey defaultName: String) -> Int {
    note(defaultName)
    return base.integer(forKey: defaultName)
  }

  override func double(forKey defaultName: String) -> Double {
    note(defaultName)
    return base.double(forKey: defaultName)
  }

  override func float(forKey defaultName: String) -> Float {
    note(defaultName)
    return base.float(forKey: defaultName)
  }

  override func bool(forKey defaultName: String) -> Bool {
    note(defaultName)
    return base.bool(forKey: defaultName)
  }

  override func url(forKey defaultName: String) -> URL? {
    note(defaultName)
    return base.url(forKey: defaultName)
  }

  override func set(_ value: Any?, forKey defaultName: String) {}
  override func set(_ value: Int, forKey defaultName: String) {}
  override func set(_ value: Float, forKey defaultName: String) {}
  override func set(_ value: Double, forKey defaultName: String) {}
  override func set(_ value: Bool, forKey defaultName: String) {}
  override func set(_ url: URL?, forKey defaultName: String) {}
  override func removeObject(forKey defaultName: String) {}
}
