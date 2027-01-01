import CloudStorage
import Foundation
import Observation
import TorrentEngine

/// Categories as the apps see them, on every system: editing them and their rules, previews of what rules and names
/// would do, changing many transfers at once with progress and undo, and what only an app can do once a transfer is
/// finished: a copy in the cloud, telling the person, and running a Shortcut or telling Tasker.
///
/// The categories are a setting (`AppSettings.categories`), so the engine always works with the same ones: it sorts
/// what's added, moves and renames finished files, unpacks archives and removes transfers at their seeding goal.
/// - Feeds and watched folders name a category with `AddTorrentOptions.category = .category(id)`, find one with
///   `category(named:)`, and say where something came from with `AddTorrentOptions.source`, which rules can ask about.
/// - The queue reads a category's rules with `TorrentSession.queueRules(for:)`.
/// - A backup takes `AppSettings.categories`, which has a version, and puts it back with `replaceAll(_:)`.
@Observable
@MainActor
final class CategoryStore {
  @ObservationIgnored private let session: TorrentSession
  @ObservationIgnored private let settings: AppSettings
  @ObservationIgnored private weak var store: TorrentStore?
  @ObservationIgnored private var eventsTask: Task<Void, Never>?
  /// Requests that are being worked on, so that one that comes twice is done once.
  @ObservationIgnored private var working: Set<String> = []

  /// Batches under way and the last few, the newest last.
  private(set) var batches: [BatchStatus] = []
  /// How many transfers are in each category, by its ID.
  private(set) var counts: [String: Int] = [:]
  /// What waits: copies to the cloud that are under way, and Shortcuts that wait until the app is open.
  private(set) var waiting: [AfterwardsRequest] = []

  /// Tells the person what was done after a transfer finished, in each app's own way.
  @ObservationIgnored var onNotify: ((_ title: String, _ body: String, _ id: TorrentID) -> Void)?
  /// Runs a Shortcut on Apple's devices, or sends the broadcast on Android. False if that can't happen now; it's tried
  /// again with `appBecameActive`.
  @ObservationIgnored var onAutomation: ((_ request: AfterwardsRequest, _ name: String) -> Bool)?
  /// The paired server whose categories this copy shows, or nil for this device's own (ServerMirror+Lists.swift). Every change
  /// goes there, and nothing touches this device's engine.
  @ObservationIgnored weak var server: ServerMirrorLists?

  init(session: TorrentSession, settings: AppSettings) {
    self.session = session
    self.settings = settings
  }

  /// Once the session has started: what waits for the app since the last time, and then whatever comes.
  func start(store: TorrentStore) {
    guard eventsTask == nil else { return }
    self.store = store
    let session = self.session
    eventsTask = Task { [weak self] in
      let batches = await session.batches()
      self?.batches = batches
      for request in await session.pendingAfterwards() { self?.handle(request) }
      for await event in session.categoryEvents {
        switch event {
        case .batch(let status): self?.note(status)
        case .afterwards(let request): self?.handle(request)
        }
      }
    }
    watchUploads()
  }

  /// What the paired server has, in the copy that shows it. This device's own store never gets it.
  func show(server counts: [String: Int], batches: [BatchStatus]) {
    if counts != self.counts { self.counts = counts }
    if batches != self.batches { self.batches = batches }
  }

  /// With every update of the transfers.
  func updated(_ update: SessionUpdate) {
    var counts: [String: Int] = [:]
    let known = Set(settings.categories.categories.map(\.id))
    for torrent in update.torrents {
      if let id = torrent.category, known.contains(id) { counts[id, default: 0] += 1 }
    }
    if counts != self.counts { self.counts = counts }
  }

  // MARK: Categories and rules

  var all: CategorySettings { settings.categories }
  var categories: [TransferCategory] { settings.categories.categories }
  var rules: [CategoryRule] { settings.categories.rules }

  func category(_ id: String?) -> TransferCategory? { settings.categories.category(id) }
  func category(named name: String) -> TransferCategory? { settings.categories.category(named: name) }

  /// A new category, at the end, with a name no other one has.
  @discardableResult
  func add(named name: String) -> TransferCategory {
    let base = name.trimmingCharacters(in: .whitespacesAndNewlines)
    let wanted = base.isEmpty ? String(localized: "New Category") : base
    let unique = NamePattern.freeName(wanted, isFile: false) { self.category(named: $0) != nil } ?? wanted
    let category = TransferCategory(name: unique)
    if let server {
      server.saveCategory(category)
      return category
    }
    change { $0.categories.append(category) }
    return category
  }

  /// Saves a category that's new or changed. On a Mac, its folders have to come from a folder picker, which keeps access to
  /// them with `FolderAccess.remember`, so that the engine may write there.
  func save(_ category: TransferCategory) {
    if let server { return server.saveCategory(category) }
    change { settings in
      if let index = settings.categories.firstIndex(where: { $0.id == category.id }) {
        settings.categories[index] = category
      } else {
        settings.categories.append(category)
      }
    }
  }

  /// Removes a category with its rules. Its transfers stay where they are, in no category.
  func remove(_ id: String) async {
    // The server takes its transfers out of it itself.
    if let server { return server.removeCategory(id) }
    // This device's own transfers, also while a paired server's are shown.
    let members = (store?.localUpdate?.torrents ?? []).filter { $0.category == id }.map(\.id)
    change { settings in
      settings.categories.removeAll { $0.id == id }
      settings.rules.removeAll { $0.category == id }
      if settings.fallback == id { settings.fallback = nil }
    }
    if !members.isEmpty { await assign(members, to: nil) }
  }

  func moveCategory(_ id: String, to position: Int) {
    if let server { return server.moveCategory(id, to: position) }
    change { Self.move(&$0.categories, id, to: position) }
  }

  func save(_ rule: CategoryRule) {
    if let server { return server.saveRule(rule) }
    change { settings in
      if let index = settings.rules.firstIndex(where: { $0.id == rule.id }) {
        settings.rules[index] = rule
      } else {
        settings.rules.append(rule)
      }
    }
  }

  func removeRule(_ id: String) {
    if let server { return server.removeRule(id) }
    change { $0.rules.removeAll { $0.id == id } }
  }

  /// Rules are tried in their order, so this decides which one wins.
  func moveRule(_ id: String, to position: Int) {
    if let server { return server.moveRule(id, to: position) }
    change { Self.move(&$0.rules, id, to: position) }
  }

  /// The category for what no rule chooses, or nil for none.
  func setFallback(_ id: String?) {
    if let server { return server.setFallback(id) }
    change { $0.fallback = id }
  }

  /// The files every transfer leaves out, unless its category says otherwise.
  func setSkip(_ rules: FileSkipRules) {
    if let server { return server.setSkip(rules) }
    change { $0.skip = rules }
  }

  /// Everything at once, such as from a backup.
  func replaceAll(_ new: CategorySettings) {
    if let server { return server.replaceCategories(new) }
    var tidied = new.tidied
    tidied.version = CategorySettings.currentVersion
    settings.categories = tidied
  }

  private func change(_ edit: (inout CategorySettings) -> Void) {
    var copy = settings.categories
    edit(&copy)
    copy.version = CategorySettings.currentVersion
    let tidied = copy.tidied
    if tidied != settings.categories { settings.categories = tidied }
  }

  private static func move<Item: Identifiable>(_ items: inout [Item], _ id: Item.ID, to position: Int) where Item.ID == String {
    guard let from = items.firstIndex(where: { $0.id == id }) else { return }
    let item = items.remove(at: from)
    items.insert(item, at: min(max(position, 0), items.count))
  }

  // MARK: Previews

  /// What rules would do with the transfers there are, before they're saved.
  func preview(_ draft: CategorySettings? = nil, trying rule: String? = nil) async -> [CategoryPreview] {
    if let server { return await server.preview(draft, trying: rule) }
    return await session.categoryPreview(draft ?? settings.categories, trying: rule)
  }

  /// What a naming pattern would call these transfers, with the folders it makes.
  func namePreview(_ pattern: String, for ids: [TorrentID], category: String? = nil) async -> [TorrentID: String] {
    if let server { return await server.namePreview(pattern, for: ids, category: category) }
    return await session.namePreview(pattern, for: ids, category: category)
  }

  /// The category that the rules choose for a torrent file that's being added, for the add sheet.
  func suggestion(for metainfo: Metainfo, source: TransferSource = .person) -> CategoryDecision {
    settings.categories.decide(TransferFacts(info: metainfo.info, trackers: metainfo.trackerTiers.flatMap { $0 }, source: source))
  }

  /// The same for a link, whose files aren't known yet: `.undecided` while the rules need them.
  func suggestion(forLink link: MagnetLink, source: TransferSource = .person) -> CategoryDecision {
    settings.categories.decide(TransferFacts(name: link.displayName ?? "", trackerHosts: link.trackers, source: source))
  }

  /// The files of a torrent that a category leaves out, for the add sheet to show them unchecked.
  func skippedFiles(of info: TorrentInfo, category: String?) -> Set<Int> {
    let files = info.contentFiles.map { FileSkipRules.File(index: $0.index, path: $0.path, size: $0.length) }
    return settings.categories.skipRules(for: category).skipped(files)
  }

  /// Where a category puts what's added, for the add sheet. Nil keeps the usual place.
  func place(of id: String?) -> SaveLocation? {
    switch category(id)?.place {
    case .folder(let path)?: .folder(URL(filePath: path, directoryHint: .isDirectory))
    case .cloud(let text)?: CloudLocation(text: text).map(SaveLocation.cloud)
    case nil: nil
    }
  }

  /// Where something that's being added without its options goes, and whether the person chose it. When a category
  /// decides the place, nobody has to be asked. Nil if the person was asked and cancelled.
  func placeForAdding(_ facts: TransferFacts, named name: String?, isAutomatic: Bool = false) -> (location: SaveLocation, isChosen: Bool)? {
    if isAutomatic || settings.categories.decidesPlace(facts) { return (settings.downloadLocation, false) }
    guard let location = settings.locationForDownload(named: name) else { return nil }
    return (location, location != settings.downloadLocation)
  }

  /// The same for links that are pasted or opened.
  func placeForAdding(links: [String], named name: String?) -> (location: SaveLocation, isChosen: Bool)? {
    let facts = links.compactMap { try? MagnetLink($0) }.map { TransferFacts(name: $0.displayName ?? "", trackerHosts: $0.trackers) }
    if !facts.isEmpty, facts.count == links.count, facts.allSatisfy(settings.categories.decidesPlace) { return (settings.downloadLocation, false) }
    guard let location = settings.locationForDownload(named: name) else { return nil }
    return (location, location != settings.downloadLocation)
  }

  // MARK: Many at once

  /// Changes many transfers, one after another. Its progress is in `batches`; it can be undone once it's done.
  @discardableResult
  func change(_ ids: [TorrentID], _ change: TransferChange) async -> String {
    // On the server, with a folder there.
    if let server { return await server.change(ids, change) }
    if let folder = change.folder { FolderAccess.remember(URL(filePath: folder, directoryHint: .isDirectory)) }
    return await session.change(ids, change)
  }

  /// Puts transfers into a category, or takes them out with nil. With `appliesSettings`, they also move to its place and
  /// take its limits, seeding goals and priority.
  @discardableResult
  func assign(_ ids: [TorrentID], to category: String?, appliesSettings: Bool = false) async -> String {
    var change = TransferChange()
    change.category = category.map { CategoryAssignment.category($0, appliesSettings: appliesSettings) } ?? CategoryAssignment.noCategory
    return await self.change(ids, change)
  }

  @discardableResult
  func relabel(_ ids: [TorrentID], adding: [String] = [], removing: [String] = []) async -> String {
    var change = TransferChange()
    change.addLabels = adding
    change.removeLabels = removing
    return await self.change(ids, change)
  }

  /// Moves the files of many transfers. Quitting in the middle is fine: the rest are moved after the next start.
  @discardableResult
  func move(_ ids: [TorrentID], to folder: URL) async -> String {
    var change = TransferChange()
    change.folder = folder.path
    return await self.change(ids, change)
  }

  func undo(_ batch: String) async {
    if let server { return server.undo(batch) }
    await session.undoBatch(batch)
  }
  /// Takes away what went wrong after these transfers finished, once the person has read it.
  func dismissProblems(_ ids: [TorrentID]) async {
    if let server { return server.dismissProblems(ids) }
    await session.dismissAfterwards(ids)
  }

  func cancel(_ batch: String) async {
    if let server { return server.cancel(batch) }
    await session.cancelBatch(batch)
  }

  private func note(_ status: BatchStatus) {
    if let index = batches.firstIndex(where: { $0.id == status.id }) { batches[index] = status } else { batches.append(status) }
    if batches.count > 10 { batches.removeFirst(batches.count - 10) }
  }

  // MARK: After finishing

  private func handle(_ request: AfterwardsRequest) {
    let key = "\(request.id.rawValue)#\(request.step)"
    guard working.insert(key).inserted else { return }
    switch request.action {
    case .copyToCloud(let text): copy(request, to: text)
    case .notify:
      onNotify?(Self.title(of: request), Self.summary(of: request), request.id)
      answer(request, .done)
    case .automation(let name):
      if onAutomation?(request, name) ?? true {
        answer(request, .done)
      } else {
        waiting.append(request)
      }
    }
  }

  /// The app is in front again: Shortcuts that waited for that run now.
  func appBecameActive() {
    for request in waiting {
      guard case .automation(let name) = request.action, onAutomation?(request, name) == true else { continue }
      waiting.removeAll { $0.id == request.id && $0.step == request.step }
      answer(request, .done)
    }
  }

  private func copy(_ request: AfterwardsRequest, to text: String) {
    guard let location = CloudLocation(text: text), store?.cloud?.account(location.account) != nil, let uploads = store?.uploads else {
      return answer(request, .failed(CloudError.connectionRemoved.localizedDescription))
    }
    // A transfer that went to the cloud has nothing on this device to copy.
    guard let content = request.content else { return answer(request, .done) }
    if !request.isHandedOver {
      uploads.add([content], to: location)
      answer(request, .handedOver)
    }
    if !waiting.contains(where: { $0.id == request.id && $0.step == request.step }) { waiting.append(request) }
    checkCopies()
  }

  /// A copy is done once nothing of it waits in the list of uploads. One that failed stays there, and so the transfer
  /// keeps its files until the person tries it again or gives up on it.
  private func checkCopies() {
    guard let uploads = store?.uploads else { return }
    for request in waiting {
      guard case .copyToCloud(let text) = request.action, let location = CloudLocation(text: text), let content = request.content else { continue }
      let path = CloudPath.join(location.path, content.lastPathComponent)
      let isLeft = uploads.items.contains { $0.location.account == location.account && ($0.location.path == path || $0.location.path.hasPrefix(path + "/")) }
      guard !isLeft else { continue }
      waiting.removeAll { $0.id == request.id && $0.step == request.step }
      answer(request, .done)
    }
  }

  private func watchUploads() {
    guard let uploads = store?.uploads else { return }
    withObservationTracking {
      _ = uploads.items.count
    } onChange: { [weak self] in
      Task { @MainActor [weak self] in
        self?.checkCopies()
        self?.watchUploads()
      }
    }
  }

  private func answer(_ request: AfterwardsRequest, _ answer: AfterwardsAnswer) {
    if answer != .handedOver { working.remove("\(request.id.rawValue)#\(request.step)") }
    let session = self.session
    Task { await session.answerAfterwards(request.id, step: request.step, answer) }
  }

  static func title(of request: AfterwardsRequest) -> String { String(localized: "“\(request.name)” Is Ready") }

  /// What's happening after a transfer finished, in words, or what went wrong. Nil once all is done.
  static func describe(_ status: AfterwardsStatus) -> String? {
    switch status.step {
    case .rename?: return String(localized: "Renaming…")
    case .move?: return String(localized: "Moving the files…")
    case .unpack?: return String(localized: "Unpacking…")
    case .copyToCloud?: return String(localized: "Copying to the cloud…")
    case .notify?: return String(localized: "Finishing…")
    case .automation?:
      #if os(iOS)
      // iOS only lets an app that's in front start a Shortcut.
      return status.isWaiting ? String(localized: "Runs its Shortcut once Swirl is open.") : String(localized: "Running its Shortcut…")
      #elseif os(Android) || os(Linux)
      return String(localized: "Telling other apps…")
      #else
      return String(localized: "Running its Shortcut…")
      #endif
    case nil: return status.problems.first
    }
  }

  /// What was done and what went wrong, one per line.
  static func summary(of request: AfterwardsRequest) -> String {
    let lines = request.results + request.problems
    return lines.isEmpty ? String(localized: "Everything its category asks for is done.") : lines.joined(separator: "\n")
  }

  /// The address that runs a Shortcut on Apple's devices, with the place of the files as its input.
  nonisolated static func shortcutURL(named name: String, input: String?) -> URL? {
    var parts = URLComponents()
    parts.scheme = "shortcuts"
    parts.host = "run-shortcut"
    parts.queryItems = [URLQueryItem(name: "name", value: name)] + (input.map { [URLQueryItem(name: "input", value: "text"), URLQueryItem(name: "text", value: $0)] } ?? [])
    return parts.url
  }
}

extension TorrentSnapshot {
  /// Whether its files are being renamed, moved or unpacked now, or wait for a copy.
  var isBeingFinished: Bool { afterwards?.step != nil }
}

extension CategoryStore {
  /// The categories' names by their IDs, for sorting.
  var names: [String: String] { Dictionary(categories.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first }) }
}
