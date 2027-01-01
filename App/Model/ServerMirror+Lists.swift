import CloudStorage
import Foundation
import Observation
import RemoteKit
import RemoteModel
import TorrentEngine

/// A paired server's categories, the uploads its cloud connections keep unfinished at their services, and the folders it
/// keeps in step with the cloud, in copies of this device's own stores that the screens show while the server is, next to
/// ServerMirror's feeds, video and audio, cloud and uploads. Every change goes to the server as the Android bridge's
/// method (Docs/MOBILE.md), shows at once, and is taken back when the server refuses. Nothing of it is kept on this device, and
/// the copies never touch this device's engine or files: the folders in them are the server's, to show and to name.
@MainActor
final class ServerMirrorLists {
  let link: ServerLink
  let categories: CategoryStore
  let sync: CloudSync
  private let settings: AppSettings
  private weak var unfinished: UnfinishedUploadList?

  /// The server's states as they came, so that one that didn't change isn't read again.
  private var applied: [String: JSONValue] = [:]
  /// What the server's states say, before this device's changes.
  private var server = Shown()
  private var changes: [Change] = []
  private var nextChange = 1
  /// Whether the server sends the `categories` state. An older one only has them among its settings, and can't change them
  /// one by one.
  private var hasCategoryState = false
  /// Once the copies end, a late answer changes nothing.
  private var isEnded = false

  enum Topic: Hashable { case categories, sync, unfinished }

  struct Shown {
    var categories = CategorySettings()
    var counts: [String: Int] = [:]
    var batches: [BatchStatus] = []
    var pairs: [RemoteStates.Sync.Pair] = []
    var unfinished: [UUID: RemoteStates.Unfinished.Account] = [:]
  }

  private struct Change {
    let id: Int
    let topics: Set<Topic>
    let apply: (inout Shown) -> Void
    let made: Date
    var confirmed: Date?
  }

  /// - Parameters:
  ///   - settings: The copy of the server's settings, whose categories this keeps as the server has them.
  ///   - cloud: The copy of the server's connections, whose unfinished uploads this shows.
  ///   - folder: The copy's own folder, emptied when it ends.
  init(link: ServerLink, store: TorrentStore, settings: AppSettings, cloud: CloudStore, folder: URL) {
    self.link = link
    self.settings = settings
    // The session is only there because the store needs one: in a server's copy, every call goes to the server instead.
    categories = CategoryStore(session: store.session, settings: settings)
    sync = CloudSync(cloud: cloud, storageURL: folder.appending(path: "Sync.json"))
    unfinished = cloud.unfinished
    categories.server = self
    sync.server = self
    cloud.unfinished.server = self
  }

  func end() { isEnded = true }

  /// What each list may do there, for the pages to say so before anything is tried.
  var canChangeCategories: Bool { hasCategoryState && link.allows("category.save") }
  var canMoveTransfers: Bool { hasCategoryState && link.allows("category.change") }
  var canManageSyncs: Bool { link.allows("sync.update") }
  var canRunSyncs: Bool { link.allows("sync.run") }
  var canRemoveUnfinished: Bool { link.allows("unfinished.remove") }
  /// The server's download folder, a place that it allows other devices to name.
  var downloadFolder: String { settings.downloadFolderPath }

  // MARK: States

  /// Puts in the server's newest states. One that can't be read leaves the last one shown.
  func take(_ states: [String: JSONValue]) {
    guard !isEnded else { return }
    settle()
    var changed: Set<Topic> = []
    if let value = fresh("categories", states), let decoded = try? RemoteStates.categories(value) {
      hasCategoryState = true
      server.categories = decoded.settings
      server.counts = decoded.counts
      server.batches = decoded.batches
      changed.insert(.categories)
    }
    if !hasCategoryState, let value = fresh("settings", states), let part = value["categories"],
      let decoded = try? RemoteStates.categorySettings(part, at: "settings.categories")
    {
      server.categories = decoded
      changed.insert(.categories)
    }
    if let value = fresh("sync", states), let decoded = try? RemoteStates.sync(value) {
      server.pairs = decoded.pairs
      changed.insert(.sync)
    }
    if let value = fresh("unfinished", states), let decoded = try? RemoteStates.unfinished(value) {
      server.unfinished = decoded.accounts
      changed.insert(.unfinished)
    }
    publish(changed)
  }

  private func fresh(_ topic: String, _ states: [String: JSONValue]) -> JSONValue? {
    guard let value = states[topic], value != applied[topic] else { return nil }
    applied[topic] = value
    return value
  }

  /// Shows the server's states with this device's changes on top.
  private func publish(_ topics: Set<Topic>) {
    guard !topics.isEmpty else { return }
    var shown = server
    for change in changes { change.apply(&shown) }
    if topics.contains(.categories) {
      let tidied = shown.categories.tidied
      if settings.categories != tidied { settings.categories = tidied }
      categories.show(server: shown.counts, batches: shown.batches)
    }
    if topics.contains(.sync) {
      var plans: [UUID: SyncPlan] = [:], totals: [UUID: SyncPlanTotals] = [:], progress: [UUID: SyncProgress] = [:], problems: [UUID: String] = [:]
      for pair in shown.pairs {
        if let plan = pair.plan {
          plans[pair.id] = Self.plan(plan)
          totals[pair.id] = SyncPlanTotals(plan)
        }
        if let p = pair.progress { progress[pair.id] = SyncProgress(done: p.done, total: p.total, bytes: p.bytes, totalBytes: p.totalBytes, current: p.current) }
        if let problem = pair.problem { problems[pair.id] = problem }
      }
      sync.show(
        server: shown.pairs.compactMap(Self.pair), plans: plans, totals: totals, planning: Set(shown.pairs.filter(\.isPlanning).map(\.id)),
        running: Set(shown.pairs.filter(\.isRunning).map(\.id)), progress: progress, problems: problems)
    }
    if topics.contains(.unfinished) {
      var looks: [UUID: UnfinishedUploadList.Look] = [:], problems: [UUID: String] = [:]
      for (account, entry) in shown.unfinished {
        looks[account] = UnfinishedUploadList.Look(uploads: entry.uploads.compactMap(Self.upload), isAsked: entry.isAsked, isComplete: entry.isComplete)
        if let problem = entry.problem { problems[account] = problem }
      }
      unfinished?.show(
        server: looks, looking: Set(shown.unfinished.filter { $0.value.isLooking }.keys),
        removing: Set(shown.unfinished.values.flatMap { $0.uploads.filter(\.isRemoving).map(\.id) }), problems: problems)
    }
  }

  /// Drops the changes that the server confirmed a while ago, and those that never got an answer.
  private func settle() {
    let now = Date()
    changes.removeAll { change in
      guard let confirmed = change.confirmed else { return now.timeIntervalSince(change.made) >= PendingChanges.patience }
      return now.timeIntervalSince(confirmed) >= PendingChanges.grace
    }
  }

  // MARK: Calls

  /// Calls one of the bridge's methods there, with a change that shows at once and goes again if the server refuses.
  /// - Parameter keeps: How long a confirmed change stays on top: false for one that the server's state replaces at once.
  @discardableResult
  private func perform(
    _ method: String, _ arguments: [String: JSONValue] = [:], changing topics: Set<Topic> = [], keeps: Bool = true, _ change: ((inout Shown) -> Void)? = nil
  ) -> Task<JSONValue?, Never> {
    let number = change.map { add($0, topics) }
    return Task {
      do {
        let answer = try await link.call(method, .object(arguments))
        if let number {
          if keeps { confirm(number) } else { drop(number) }
        }
        return answer
      } catch {
        if let number { drop(number) }
        link.report(error)
        return nil
      }
    }
  }

  private func add(_ change: @escaping (inout Shown) -> Void, _ topics: Set<Topic>) -> Int {
    let id = nextChange
    nextChange += 1
    changes.append(Change(id: id, topics: topics, apply: change, made: Date()))
    publish(topics)
    return id
  }

  private func confirm(_ id: Int) {
    guard let index = changes.firstIndex(where: { $0.id == id }) else { return }
    changes[index].confirmed = Date()
  }

  private func drop(_ id: Int) {
    guard let index = changes.firstIndex(where: { $0.id == id }) else { return }
    let topics = changes[index].topics
    changes.remove(at: index)
    publish(topics)
  }

  // MARK: Categories

  /// A server that doesn't send its categories as a state takes no changes of them one by one: it says so.
  private func categoryCall(_ method: String, _ arguments: [String: JSONValue], _ change: @escaping (inout Shown) -> Void) {
    guard hasCategoryState else { return link.report(ServerLinkError.olderServer) }
    perform(method, arguments, changing: [.categories], change)
  }

  func saveCategory(_ category: TransferCategory) {
    guard let form = ServerMirror.json(category) else { return link.report(ServerLinkError.unreadable) }
    categoryCall("category.save", ["category": form]) { shown in
      if let index = shown.categories.categories.firstIndex(where: { $0.id == category.id }) {
        shown.categories.categories[index] = category
      } else {
        shown.categories.categories.append(category)
      }
    }
  }

  func removeCategory(_ id: String) {
    categoryCall("category.remove", ["id": .string(id)]) { shown in
      shown.categories.categories.removeAll { $0.id == id }
      shown.categories.rules.removeAll { $0.category == id }
      if shown.categories.fallback == id { shown.categories.fallback = nil }
      shown.counts[id] = nil
    }
  }

  func moveCategory(_ id: String, to position: Int) {
    categoryCall("category.reorder", ["id": .string(id), "to": .integer(Int64(position))]) { Self.move(&$0.categories.categories, id, to: position) }
  }

  func saveRule(_ rule: CategoryRule) {
    guard let form = ServerMirror.json(rule) else { return link.report(ServerLinkError.unreadable) }
    categoryCall("category.saveRule", ["rule": form]) { shown in
      if let index = shown.categories.rules.firstIndex(where: { $0.id == rule.id }) {
        shown.categories.rules[index] = rule
      } else {
        shown.categories.rules.append(rule)
      }
    }
  }

  func removeRule(_ id: String) { categoryCall("category.removeRule", ["id": .string(id)]) { $0.categories.rules.removeAll { $0.id == id } } }

  func moveRule(_ id: String, to position: Int) {
    categoryCall("category.reorderRule", ["id": .string(id), "to": .integer(Int64(position))]) { Self.move(&$0.categories.rules, id, to: position) }
  }

  func setFallback(_ id: String?) {
    var arguments: [String: JSONValue] = [:]
    if let id { arguments["id"] = .string(id) }
    categoryCall("category.setFallback", arguments) { $0.categories.fallback = id }
  }

  func setSkip(_ rules: FileSkipRules) {
    guard let form = ServerMirror.json(rules) else { return link.report(ServerLinkError.unreadable) }
    categoryCall("category.setSkip", ["skip": form]) { $0.categories.skip = rules }
  }

  func replaceCategories(_ new: CategorySettings) {
    guard let form = ServerMirror.json(new) else { return link.report(ServerLinkError.unreadable) }
    categoryCall("category.replace", ["settings": form]) { $0.categories = new }
  }

  /// What rules would do with the server's transfers, as the server decides it.
  func preview(_ draft: CategorySettings?, trying rule: String?) async -> [CategoryPreview] {
    var arguments: [String: JSONValue] = [:]
    if let draft, let form = ServerMirror.json(draft) { arguments["settings"] = form }
    if let rule { arguments["rule"] = .string(rule) }
    guard let answer = try? await link.call("category.preview", .object(arguments)) else { return [] }
    return (try? RemoteStates.categoryPreview(answer))?.values ?? []
  }

  func namePreview(_ pattern: String, for ids: [TorrentID], category: String?) async -> [TorrentID: String] {
    var arguments: [String: JSONValue] = ["pattern": .string(pattern), "ids": .array(ids.map { .string($0.rawValue) })]
    if let category { arguments["category"] = .string(category) }
    guard let answer = try? await link.call("category.previewName", .object(arguments)) else { return [:] }
    return (try? RemoteStates.namePreview(answer)) ?? [:]
  }

  /// Changes many of the server's transfers there, which shows in their states and in its batches. The batch's id, or an
  /// empty one when the server refused, which then says why. RemoteModel has a `TransferChange` of its own, for one transfer.
  func change(_ ids: [TorrentID], _ change: TorrentEngine.TransferChange) async -> String {
    guard hasCategoryState else {
      link.report(ServerLinkError.olderServer)
      return ""
    }
    guard let form = ServerMirror.json(change) else {
      link.report(ServerLinkError.unreadable)
      return ""
    }
    do {
      let answer = try await link.call("category.change", ["ids": .array(ids.map { .string($0.rawValue) }), "change": form])
      return answer["batch"]?.stringValue ?? ""
    } catch {
      link.report(error)
      return ""
    }
  }

  func undo(_ batch: String) { perform("category.undo", ["batch": .string(batch)]) }
  func cancel(_ batch: String) { perform("category.cancel", ["batch": .string(batch)]) }
  func dismissProblems(_ ids: [TorrentID]) { perform("category.dismiss", ["ids": .array(ids.map { .string($0.rawValue) })]) }

  private static func move<Item: Identifiable>(_ items: inout [Item], _ id: Item.ID, to position: Int) where Item.ID == String {
    guard let from = items.firstIndex(where: { $0.id == id }) else { return }
    let item = items.remove(at: from)
    items.insert(item, at: min(max(position, 0), items.count))
  }

  // MARK: Folders kept in step

  func isSyncRunning(_ id: UUID) -> Bool { sync.serverRunning.contains(id) }

  /// A folder on the server, which the server checks against the folders it allows other devices to name.
  func addSync(folder: String, cloud location: CloudLocation, direction: SyncPair.Direction, options: SyncOptions, schedule: SyncPair.Schedule) {
    let arguments: [String: JSONValue] = [
      "folder": .string(folder), "id": .string(location.account.uuidString), "path": .string(location.path), "direction": .string(direction.rawValue),
      "replacesChanged": .bool(options.replacesChanged), "mirrorsDeletions": .bool(options.mirrorsDeletions), "includesHidden": .bool(options.includesHidden),
      "schedule": .string(schedule.rawValue),
    ]
    let pending = RemoteStates.Sync.Pair(
      pending: UUID(), folder: folder, account: location.account, path: location.path, direction: direction.rawValue, schedule: schedule.rawValue,
      replacesChanged: options.replacesChanged, mirrorsDeletions: options.mirrorsDeletions, includesHidden: options.includesHidden)
    // The server makes its own id, and its state has the pair by the time it answers.
    perform("sync.add", arguments, changing: [.sync], keeps: false) { $0.pairs.append(pending) }
  }

  func updateSync(_ id: UUID, options: SyncOptions?, schedule: SyncPair.Schedule?) {
    var arguments: [String: JSONValue] = ["sync": .string(id.uuidString)]
    if let options {
      arguments["replacesChanged"] = .bool(options.replacesChanged)
      arguments["mirrorsDeletions"] = .bool(options.mirrorsDeletions)
      arguments["includesHidden"] = .bool(options.includesHidden)
    }
    if let schedule { arguments["schedule"] = .string(schedule.rawValue) }
    perform("sync.update", arguments, changing: [.sync]) { shown in
      guard let index = shown.pairs.firstIndex(where: { $0.id == id }) else { return }
      if let options {
        shown.pairs[index].replacesChanged = options.replacesChanged
        shown.pairs[index].mirrorsDeletions = options.mirrorsDeletions
        shown.pairs[index].includesHidden = options.includesHidden
      }
      if let schedule { shown.pairs[index].schedule = schedule.rawValue }
      // Other choices make another plan.
      shown.pairs[index].plan = nil
    }
  }

  func removeSync(_ id: UUID) { perform("sync.remove", ["sync": .string(id.uuidString)], changing: [.sync]) { $0.pairs.removeAll { $0.id == id } } }

  func cancelSync(_ id: UUID) {
    perform("sync.cancel", ["sync": .string(id.uuidString)], changing: [.sync]) { shown in
      guard let index = shown.pairs.firstIndex(where: { $0.id == id }) else { return }
      shown.pairs[index].isRunning = false
      shown.pairs[index].isPlanning = false
    }
  }

  func previewSync(_ id: UUID) {
    guard server.pairs.first(where: { $0.id == id })?.isPlanning != true else { return }
    perform("sync.preview", ["sync": .string(id.uuidString)], changing: [.sync], keeps: false) { shown in
      guard let index = shown.pairs.firstIndex(where: { $0.id == id }) else { return }
      shown.pairs[index].isPlanning = true
      shown.pairs[index].problem = nil
    }
  }

  func runSync(_ id: UUID, confirmed: Bool) {
    perform("sync.run", ["sync": .string(id.uuidString), "confirmed": .bool(confirmed)], changing: [.sync], keeps: false) { shown in
      guard let index = shown.pairs.firstIndex(where: { $0.id == id }) else { return }
      shown.pairs[index].isRunning = true
      shown.pairs[index].progress = RemoteStates.Sync.Progress()
      shown.pairs[index].plan = nil
    }
  }

  // MARK: Unfinished uploads

  /// Whether the server's connection keeps unfinished uploads that it can find: only those are in its state.
  func canTidy(_ account: UUID) -> Bool { server.unfinished[account] != nil }

  func rememberUnfinished(_ account: UUID) {
    guard server.unfinished[account]?.isAsked != true else { return }
    perform("unfinished.remember", ["id": .string(account.uuidString)])
  }

  func lookForUnfinished(_ account: UUID) {
    guard server.unfinished[account]?.isLooking != true else { return }
    perform("unfinished.look", ["id": .string(account.uuidString)], changing: [.unfinished], keeps: false) { shown in
      shown.unfinished[account]?.isLooking = true
      shown.unfinished[account]?.problem = nil
    }
  }

  func removeUnfinished(_ ids: [String], in account: UUID) {
    guard !ids.isEmpty else { return }
    let chosen = Set(ids)
    let arguments: [String: JSONValue] =
      chosen.count == 1 ? ["id": .string(account.uuidString), "upload": .string(ids[0])] : ["id": .string(account.uuidString)]
    perform(chosen.count == 1 ? "unfinished.remove" : "unfinished.removeSwirls", arguments, changing: [.unfinished], keeps: false) { shown in
      guard var entry = shown.unfinished[account] else { return }
      for index in entry.uploads.indices where chosen.contains(entry.uploads[index].id) { entry.uploads[index].isRemoving = true }
      shown.unfinished[account] = entry
    }
  }

  // MARK: Reading

  /// A folder the server keeps in step, in the form this device keeps its own. Its folder is the server's, which nothing here opens.
  static func pair(_ pair: RemoteStates.Sync.Pair) -> SyncPair? {
    guard let direction = SyncPair.Direction(rawValue: pair.direction) else { return nil }
    let options = SyncOptions(replacesChanged: pair.replacesChanged, mirrorsDeletions: pair.mirrorsDeletions, includesHidden: pair.includesHidden)
    return SyncPair(
      id: pair.id, folder: URL(filePath: pair.folder.isEmpty ? "/" : pair.folder, directoryHint: .isDirectory),
      cloud: CloudLocation(account: pair.account, path: pair.path), direction: direction, options: options,
      schedule: SyncPair.Schedule(rawValue: pair.schedule) ?? .manual, lastRun: pair.lastRun, lastResult: pair.lastResult, lastFailed: pair.lastFailed)
  }

  /// The steps the server sent, each said in this device's language where its reason is known. How many there are of each, and
  /// the bytes, are in `SyncPlanTotals`, since the server only sends the first of each kind.
  static func plan(_ plan: RemoteStates.Sync.Plan) -> SyncPlan {
    func steps(_ list: [RemoteStates.Sync.Step], _ action: String) -> [JSONValue] {
      list.map { step in
        var members: [String: JSONValue] = ["action": .string(action), "source": ["path": .string(step.path), "size": 0]]
        // A deletion is of what's at the destination.
        if action == "delete" { members["destination"] = members.removeValue(forKey: "source") }
        if let reason = step.reason, SyncStep.Reason(rawValue: reason) != nil { members["reason"] = .string(reason) }
        return .object(members)
      }
    }
    // What's left alone without a reason this version knows is said as having changed at the destination, the most careful one.
    let left = plan.left.map { step in
      var step = step
      if step.reason.flatMap(SyncStep.Reason.init(rawValue:)) == nil { step.reason = SyncStep.Reason.changedThere.rawValue }
      return step
    }
    let all = steps(plan.copies, "copy") + steps(plan.replacements, "replace") + steps(plan.deletions, "delete") + steps(left, "leave")
    let decoded = (try? JSONDecoder().decode([SyncStep].self, from: JSONValue.array(all).serialized)) ?? []
    return SyncPlan(steps: decoded)
  }

  /// One upload that the server's connection keeps unfinished, to show here: removing it goes to the server by its id.
  static func upload(_ upload: RemoteStates.Unfinished.Upload) -> UnfinishedUpload? {
    guard let kind = UnfinishedUpload.Kind(rawValue: upload.kind) else { return nil }
    return UnfinishedUpload(
      shown: upload.id, kind: kind, path: upload.path, shownPath: upload.path, started: upload.started, stored: upload.stored, isAtLeast: upload.isAtLeast,
      expires: upload.expires, isSwirls: upload.isSwirls)
  }
}

/// How many steps of each kind a sync of the server's would take, and what it would copy, which the steps the server sends
/// don't add up to once there are many.
struct SyncPlanTotals: Hashable {
  var copies = 0
  var replacements = 0
  var deletions = 0
  var left = 0
  var unchanged = 0
  var bytes: Int64 = 0

  init(_ plan: RemoteStates.Sync.Plan) {
    copies = plan.copyCount
    replacements = plan.replacementCount
    deletions = plan.deletionCount
    left = plan.leftCount
    unchanged = plan.unchanged
    bytes = plan.bytes
  }

  /// "To copy: …", as `SyncWords.total` says it for a plan of this device.
  var words: String { String(localized: "To copy: \(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file))") }
}

extension ServerMirror {
  /// The server's categories, folders kept in step and unfinished uploads, as the screens show them instead of this device's.
  var categories: CategoryStore { lists.categories }
  var sync: CloudSync { lists.sync }
}

extension TorrentStore {
  /// The categories that the screens about transfers show: the server's while one is shown, otherwise this device's. What adds
  /// on this device, its own add sheets and its time plans keep using `categories`.
  var shownCategories: CategoryStore { servers?.mirror?.categories ?? categories }
}
