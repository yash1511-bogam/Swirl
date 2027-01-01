import Foundation
import NetworkRoute
import Observation
import RemoteKit
import RemoteModel
import TorrentEngine

/// A paired server's own pages while it's shown: its route with the Test, what its watched folders did, its backups with
/// their automatic copies, moving in from other apps there, its bans, its history and its diagnostics report. What's settings
/// (the queue with its time plans and conditions, the route's rules, the watched folders and the automatic backups) goes through
/// the copy of its settings (AppSettings+Server.swift); everything else is one of the bridge's methods (Docs/MOBILE.md), which
/// the pages offer by the rights this device has there (RemoteKit's Rights.swift). Nothing of it is kept on this device, and
/// nothing here touches this device's own route, folders, backups or engine: paths are the server's, to show and to name.
@Observable
@MainActor
final class ServerMirrorPages {
  let link: ServerLink
  /// The copy of the server's settings, with its download folder, categories, watched folders and automatic backups.
  let settings: AppSettings
  /// The `route` state, or nil before the server sent one: an older server has none.
  private(set) var route: RemoteStates.Route?
  /// The `backups` state, or nil before the server sent one.
  private(set) var backups: RemoteStates.Backups?
  private(set) var watched = RemoteStates.WatchedFolders()

  @ObservationIgnored private var applied: [String: JSONValue] = [:]
  @ObservationIgnored private var isEnded = false

  init(link: ServerLink, settings: AppSettings) {
    self.link = link
    self.settings = settings
  }

  /// Once the copies end, a late answer changes nothing.
  func end() { isEnded = true }

  var name: String { link.name }

  /// Whether this device may call that there. Pages show what it may do, and say why the rest is disabled.
  func may(_ method: String, _ arguments: JSONValue = [:]) -> Bool { link.allows(method, arguments) }

  /// Whether the server's settings may be changed from here: the route's rules, the time plans, the watched folders and the
  /// automatic backups are among them.
  var canChangeSettings: Bool { may("settings.set") }

  // MARK: States

  func take(_ states: [String: JSONValue]) {
    guard !isEnded else { return }
    // One that can't be read leaves the last one shown.
    if let value = fresh("route", states), let decoded = try? RemoteStates.route(value) { route = decoded }
    if let value = fresh("backups", states), let decoded = try? RemoteStates.backups(value) { backups = decoded }
    if let value = fresh("watchedFolders", states), let decoded = try? RemoteStates.watchedFolders(value) { watched = decoded }
  }

  private func fresh(_ topic: String, _ states: [String: JSONValue]) -> JSONValue? {
    guard let value = states[topic], value != applied[topic] else { return nil }
    applied[topic] = value
    return value
  }

  /// Calls it there, and says why when it doesn't work.
  func perform(_ method: String, _ arguments: [String: JSONValue] = [:]) {
    Task {
      do { try await link.call(method, .object(arguments)) } catch { if !isEnded { link.report(error) } }
    }
  }

  private func call(_ method: String, _ arguments: [String: JSONValue] = [:]) async throws -> JSONValue {
    let answer = try await link.call(method, .object(arguments))
    guard !isEnded else { throw RemoteError.closed }
    return answer
  }

  // MARK: Route

  /// One of the server's networks for all of its traffic. The server remembers it by more than its name.
  func useInterface(_ name: String) { perform("route.useInterface", ["name": .string(name)]) }

  /// Which of the server's networks is its VPN, or nil to find it by itself.
  func pickVPN(_ name: String?) { perform("route.pickVPN", name.map { ["name": .string($0)] } ?? [:]) }

  /// The server's proxy, or none. The password goes into the server's encrypted store and never comes back.
  func setProxy(_ proxy: ProxyServer?, password: String?) async throws { _ = try await call("route.setProxy", try Self.proxyArguments(proxy, password: password)) }

  /// {proxy?, password?}: without a proxy it's removed; without a password the saved one stays, and an empty one removes it.
  static func proxyArguments(_ proxy: ProxyServer?, password: String?) throws -> [String: JSONValue] {
    var arguments: [String: JSONValue] = [:]
    if let proxy {
      // Its Codable form never has the password.
      guard let form = ServerMirror.json(proxy) else { throw ServerLinkError.unreadable }
      arguments["proxy"] = form
    }
    if let password { arguments["password"] = .string(password) }
    return arguments
  }

  /// An exception, which the server reads and refuses with the reason if it can't take it.
  func addException(_ text: String) async throws { _ = try await call("route.addException", ["text": .string(text)]) }

  func testRoute() { perform("route.test") }

  /// Only while it runs, and only where this device may start it: leaving the page doesn't ask for anything else.
  func stopTestingRoute() {
    guard route?.isTesting == true, may("route.stopTest") else { return }
    perform("route.stopTest")
  }

  // MARK: Connection

  /// Asks the server's router again at once to open its listening port, as "Try Again" does on this device.
  func retryPortMapping() { perform("portMapping.retry") }

  /// The server's check from outside: the service of its build connects back to the server. What it finds comes with its updates.
  func checkReachability() { perform("reachability.check") }

  // MARK: Bans and blocklists

  func bans() async throws -> [AddressBan] { try RemoteStates.bans(try await call("ban.list")).values }

  func ban(_ address: String, forADay: Bool, in torrent: TorrentID?) {
    var arguments: [String: JSONValue] = ["host": .string(address), "forADay": .bool(forADay)]
    if let torrent { arguments["id"] = .string(torrent.rawValue) }
    perform("ban.add", arguments)
  }

  func liftBan(_ address: String) { perform("ban.lift", ["host": .string(address)]) }
  func liftAllBans() { perform("ban.liftAll") }
  func updateBlocklists() { perform("blocklist.update") }

  // MARK: History, mobile data and diagnostics

  func history(since day: String?) async throws -> [HistoryEntry] {
    var arguments: [String: JSONValue] = [:]
    if let day { arguments["since"] = .string(day) }
    return try RemoteStates.history(try await call("history.get", arguments)).values
  }

  /// All of the server's history as a file, made on this device from what it sends, with the names of its categories.
  func historyFile(as format: HistoryFormat, names: [String: String]) async throws -> Data {
    let entries = try await history(since: nil)
    return try await Task.detached(priority: .userInitiated) { try HistoryEntry.file(entries, as: format, names: names) }.value
  }

  func deleteHistory() { perform("history.delete") }
  func resetMobileData() { perform("mobileData.reset") }

  /// The server's own report: it describes itself, and addresses and paths are left out.
  func diagnosticsReport() async throws -> String { try RemoteStates.diagnostics(try await call("diagnostics.report")) }

  // MARK: Backups

  /// A new backup in a folder on the server. From afar it's always encrypted with the password the person gives, so that what
  /// it holds is never in the clear on the server's disk.
  func backUp(into folder: String, password: String) async throws -> RemoteStates.BackupMade {
    try RemoteStates.backupMade(try await call("backup.create", Self.backupArguments(folder: folder, password: password, date: Date())))
  }

  /// {path, password}, with the file named the way this device names its own backups.
  static func backupArguments(folder: String, password: String, date: Date) -> [String: JSONValue] {
    let base = folder.hasSuffix("/") ? String(folder.dropLast()) : folder
    return ["path": .string(base + "/" + BackupStore.fileName(for: date) + "." + BackupStore.fileExtension), "password": .string(password)]
  }

  /// Reads a backup there: a file in a folder it lets other devices name, or one of its automatic copies by name.
  func openBackup(path: String?, copy: String?, password: String?) async throws -> RemoteStates.BackupPreview {
    try RemoteStates.backupPreview(try await call("backup.open", Self.openArguments(path: path, copy: copy, password: password)))
  }

  static func openArguments(path: String?, copy: String?, password: String?) -> [String: JSONValue] {
    var arguments: [String: JSONValue] = [:]
    if let copy { arguments["copy"] = .string(copy) } else if let path { arguments["path"] = .string(path) }
    if let password, !password.isEmpty { arguments["password"] = .string(password) }
    return arguments
  }

  /// What a restore brings back, and where the backup's folders are on the server.
  struct RestoreChoice: Equatable {
    var transfers = true
    var settings = true
    var feeds = true
    var connections = true
    var folders: [RemoteStates.FolderPair] = []
    /// Where what has no place goes. Empty leaves it to the server: its download folder, or the first folder it allows.
    var fallbackFolder = ""
    var replacesExisting = false
    var checksEverything = false
  }

  func restore(token: String, _ choice: RestoreChoice) async throws -> RemoteStates.RestoreSummary {
    try RemoteStates.restoreSummary(try await call("backup.restore", Self.restoreArguments(token: token, choice)))
  }

  static func restoreArguments(token: String, _ choice: RestoreChoice) -> [String: JSONValue] {
    var arguments: [String: JSONValue] = [
      "token": .string(token), "transfers": .bool(choice.transfers), "settings": .bool(choice.settings), "feeds": .bool(choice.feeds),
      "connections": .bool(choice.connections), "replacesExisting": .bool(choice.replacesExisting), "check": .string(check(choice.checksEverything)),
      "folders": folders(choice.folders),
    ]
    if let fallback = fallback(choice.fallbackFolder) { arguments["fallbackFolder"] = .string(fallback) }
    return arguments
  }

  /// Lets go of what `backup.open` read there.
  func closeBackup(_ token: String) {
    guard may("backup.close") else { return }
    perform("backup.close", ["token": .string(token)])
  }

  func cancelBackupWork() { perform("backup.cancel") }
  func makeAutomaticCopy() async throws { _ = try await call("backup.makeCopy") }

  /// The password for the server's automatic copies. An empty one makes them without.
  func setAutomaticPassword(_ password: String) async throws { _ = try await call("backup.setPassword", ["password": .string(password)]) }

  /// Every transfer's torrent file, or its link, into a folder there.
  func export(to folder: String) async throws -> RemoteStates.ExportMade {
    try RemoteStates.exportMade(try await call("backup.export", ["folder": .string(folder)]))
  }

  func libraryIsHealthy() async throws -> Bool { try RemoteStates.isHealthy(try await call("backup.health")) }

  func repair(torrentFolders: [String], dataFolders: [String]) async throws -> RemoteStates.RepairMade {
    try RemoteStates.repairMade(try await call("backup.repair", Self.repairArguments(torrentFolders: torrentFolders, dataFolders: dataFolders)))
  }

  /// Most folders of each kind that a repair names, as on the web page.
  static let mostRepairFolders = 20

  /// {torrentFolders, dataFolders}: whole paths on the server, each once. With none, the repair uses only what the server keeps
  /// itself; the server checks the others against the folders it lets other devices name.
  static func repairArguments(torrentFolders: [String], dataFolders: [String]) -> [String: JSONValue] {
    func paths(_ folders: [String]) -> JSONValue {
      var seen = Set<String>()
      return .array(
        folders.compactMap(ServerMirrorPages.serverPath).filter { seen.insert($0).inserted }.prefix(ServerMirrorPages.mostRepairFolders).map(JSONValue.string))
    }
    return ["torrentFolders": paths(torrentFolders), "dataFolders": paths(dataFolders)]
  }

  // MARK: Moving in from other apps

  func detectClient(in folder: String) async throws -> TorrentClient? { try RemoteStates.detectedClient(try await call("import.detect", ["folder": .string(folder)])) }

  func scan(_ client: TorrentClient, in folder: String) async throws -> RemoteStates.ImportScan {
    try RemoteStates.importScan(try await call("import.scan", ["client": .string(client.rawValue), "folder": .string(folder)]))
  }

  /// How another app's transfers come in on the server.
  struct ImportChoice: Equatable {
    var folders: [RemoteStates.FolderPair] = []
    var fallbackFolder = ""
    /// The other app's categories, by name, and the server's categories they go into, by ID.
    var categories: [String: String] = [:]
    var categoriesBecomeLabels = true
    var keepsStates = false
    var checksEverything = false
  }

  static func importArguments(token: String, _ choice: ImportChoice) -> [String: JSONValue] {
    var arguments: [String: JSONValue] = [
      "token": .string(token), "folders": folders(choice.folders), "categories": .object(choice.categories.mapValues(JSONValue.string)),
      "categoriesBecomeLabels": .bool(choice.categoriesBecomeLabels), "keepsStates": .bool(choice.keepsStates), "check": .string(check(choice.checksEverything)),
    ]
    if let fallback = fallback(choice.fallbackFolder) { arguments["fallbackFolder"] = .string(fallback) }
    return arguments
  }

  func previewImport(token: String, _ choice: ImportChoice) async throws -> [RemoteStates.ImportItem] {
    try RemoteStates.importPreview(try await call("import.preview", Self.importArguments(token: token, choice))).values
  }

  /// Categories of the server's own for the other app's, by name: {name: ID}.
  func makeCategories(_ names: [String]) async throws -> [String: String] {
    let answer = try await call("import.makeCategories", ["names": .array(names.prefix(CategorySettings.maximumCategories).map(JSONValue.string))])
    guard case .object(let made) = answer else { return [:] }
    return made.compactMapValues { value in value.stringValue.flatMap { $0.utf8.count <= 128 ? $0 : nil } }
  }

  func runImport(token: String, _ choice: ImportChoice) async throws -> RemoteStates.TransferReport {
    try RemoteStates.importReport(try await call("import.run", Self.importArguments(token: token, choice)))
  }

  func closeImport(_ token: String) {
    guard may("import.close") else { return }
    perform("import.close", ["token": .string(token)])
  }

  private static func folders(_ pairs: [RemoteStates.FolderPair]) -> JSONValue {
    // A folder that's left empty goes where the server puts what has no place.
    .array(pairs.filter { !$0.to.trimmingCharacters(in: .whitespaces).isEmpty }.map { ["from": .string($0.from), "to": .string($0.to)] })
  }

  private static func check(_ everything: Bool) -> String { (everything ? ImportCheck.full : ImportCheck.quick).rawValue }

  /// Left out rather than empty, which the server would take for a folder.
  private static func fallback(_ text: String) -> String? {
    let folder = text.trimmingCharacters(in: .whitespacesAndNewlines)
    return folder.isEmpty ? nil : folder
  }

  // MARK: Watched folders

  /// A folder on the server to watch, by its path there. Nil when it can't be one, is watched already, or there are as many as
  /// can be. The server checks that it's one it lets other devices name.
  @discardableResult
  func addWatchedFolder(path: String) -> WatchedFolder? {
    guard let path = Self.serverPath(path), settings.watchedFolders.folders.count < WatchedFolderSettings.maximumFolders,
      !settings.watchedFolders.folders.contains(where: { $0.path == path })
    else { return nil }
    let name = path.split(separator: "/").last.map(String.init) ?? path
    let folder = WatchedFolder(name: name, path: path)
    settings.watchedFolders.folders.append(folder)
    return folder
  }

  func saveWatchedFolder(_ folder: WatchedFolder) {
    guard let index = settings.watchedFolders.folders.firstIndex(where: { $0.id == folder.id }) else { return }
    settings.watchedFolders.folders[index] = folder
  }

  func removeWatchedFolder(_ id: String) { settings.watchedFolders.folders.removeAll { $0.id == id } }

  #if canImport(Darwin)
  /// What a folder of the server's did, for its row, in the words this device uses for its own. Android says it in Kotlin.
  func summary(of folder: WatchedFolder) -> String {
    guard folder.isEnabled else { return String(localized: "Off") }
    let status = watched.folders[folder.id]
    if let problem = status?.problem { return problem }
    var parts: [String] = []
    if let status, status.added > 0 { parts.append(String(localized: "Added: \(status.added)")) }
    if let status, status.waiting > 0 { parts.append(String(localized: "Waiting until complete: \(status.waiting)")) }
    if let date = status?.lastLook {
      let when = date.formatted(.relative(presentation: .named))
      parts.append(String(localized: "Looked \(when)"))
    } else {
      parts.append(String(localized: "Not looked into yet"))
    }
    return parts.joined(separator: " · ")
  }
  #endif

  // MARK: Folders there

  /// Folders on the server that it's known to let other devices name: its download folder, the folders of its categories and its
  /// watched folders. A device can't list the server's folders, so these are offered, and any other is typed.
  var knownFolders: [String] {
    var folders = [settings.downloadFolderPath]
    folders += settings.categories.categories.compactMap { $0.place?.folder }
    folders += settings.watchedFolders.folders.compactMap(\.path)
    if !settings.backupFolderPath.isEmpty { folders.append(settings.backupFolderPath) }
    var seen = Set<String>()
    return folders.compactMap(Self.serverPath).filter { seen.insert($0).inserted }.prefix(30).map { $0 }
  }

  /// A whole path on the server, trimmed, or nil for what can't be one.
  static func serverPath(_ text: String) -> String? {
    let path = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard path.hasPrefix("/"), path.utf8.count <= 4_096, !path.contains("\0"), !path.unicodeScalars.contains(where: { CharacterSet.newlines.contains($0) }) else {
      return nil
    }
    return path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
  }
}

extension ServerMirror {
  /// Whether this device may do that on the server that's shown.
  func may(_ method: String, _ arguments: JSONValue = [:]) -> Bool { pages.may(method, arguments) }
}

extension TorrentStore {
  /// The shown server's pages, or nil while this device is shown.
  var shownPages: ServerMirrorPages? { remote == nil ? nil : servers?.mirror?.pages }

  /// The copies of the server that's shown, or nil while this device is shown.
  var shownMirror: ServerMirror? { remote == nil ? nil : servers?.mirror }

  /// Whether the shown device lets this one do that: this device always, a server by the rights it gave.
  func allowsShown(_ method: String, _ arguments: JSONValue = [:]) -> Bool { remote?.allows(method, arguments) ?? true }
}
