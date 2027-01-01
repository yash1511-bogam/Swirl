import Foundation
import Observation
import TorrentEngine

/// `category.*`: categories and their rules, previews, changing many transfers at once, and what Kotlin does after a
/// transfer finished. Docs/MOBILE.md lists the methods and events.
extension Engine {
  /// Events: `categories` whenever they or their batches change; `category.notify` and `category.automation` when a
  /// category says to tell the person, or to send Tasker's broadcast, once a transfer is finished.
  func startCategories() {
    let categories = store.categories
    categories.onNotify = { title, body, id in Events.send("category.notify", ["id": id.rawValue, "title": title, "body": body]) }
    categories.onAutomation = { request, name in
      Events.send("category.automation", JSON.afterwards(request, automation: name))
      return true
    }
    watchCategories()
  }

  /// Sends `categories` now, and again whenever they or their batches change. A host that lends its stores keeps its own hooks.
  func watchCategories() {
    guard !isStopped else { return }
    let state = withObservationTracking { categoriesState } onChange: { [weak self] in
      Task { @MainActor [weak self] in
        // Batches change many times a second.
        try? await Task.sleep(for: .milliseconds(200))
        self?.watchCategories()
      }
    }
    Events.send("categories", state)
  }

  var categoriesState: JSON.Object {
    let categories = store.categories
    return [
      "settings": JSON.encode(categories.all), "counts": categories.counts, "batches": categories.batches.map(JSON.batch),
      "waiting": categories.waiting.map { JSON.afterwards($0, automation: nil) },
    ]
  }

  func categoryCall(_ method: String, _ a: Arguments) async throws -> Any? {
    let categories = store.categories
    switch method {
    case "category.list": return categoriesState
    case "category.add": return JSON.encode(categories.add(named: a.optionalText("name") ?? ""))
    case "category.save": categories.save(try JSON.decode(TransferCategory.self, a.values["category"]))
    case "category.remove": await categories.remove(try a.text("id"))
    case "category.reorder": categories.moveCategory(try a.text("id"), to: a.integer("to") ?? 0)
    case "category.saveRule": categories.save(try JSON.decode(CategoryRule.self, a.values["rule"]))
    case "category.removeRule": categories.removeRule(try a.text("id"))
    case "category.reorderRule": categories.moveRule(try a.text("id"), to: a.integer("to") ?? 0)
    case "category.setFallback": categories.setFallback(a.optionalText("id"))
    case "category.setSkip": categories.setSkip(try JSON.decode(FileSkipRules.self, a.values["skip"]))
    case "category.replace": categories.replaceAll(try JSON.decode(CategorySettings.self, a.values["settings"]))
    case "category.preview":
      let draft = try a.values["settings"].map { try JSON.decode(CategorySettings.self, $0) }
      return await categories.preview(draft, trying: a.optionalText("rule")).map(JSON.preview)
    case "category.previewName":
      let names = await categories.namePreview(try a.text("pattern"), for: try a.torrents(), category: a.optionalText("category"))
      return Dictionary(uniqueKeysWithValues: names.map { ($0.key.rawValue, $0.value) })
    case "category.suggest": return suggestion(a)
    case "category.assign":
      return ["batch": await categories.assign(try a.torrents(), to: a.optionalText("category"), appliesSettings: a.flag("appliesSettings"))]
    case "category.change": return ["batch": await categories.change(try a.torrents(), try JSON.decode(TransferChange.self, a.values["change"]))]
    case "category.moveTransfers":
      return ["batch": await categories.move(try a.torrents(), to: URL(filePath: try a.text("folder"), directoryHint: .isDirectory))]
    case "category.relabel": return ["batch": await categories.relabel(try a.torrents(), adding: a.texts("adding"), removing: a.texts("removing"))]
    case "category.undo": await categories.undo(try a.text("batch"))
    case "category.cancel": await categories.cancel(try a.text("batch"))
    case "category.dismiss": await categories.dismissProblems(try a.torrents())
    default: throw BridgeError.unknownMethod(method)
    }
    return nil
  }

  /// What the rules say about something that's being added: {name, trackers, files?:[{path,length}], source?}.
  private func suggestion(_ a: Arguments) -> JSON.Object {
    let files = a.list("files").compactMap { $0 as? JSON.Object }.enumerated().map { index, file in
      FileSkipRules.File(index: (file["index"] as? NSNumber)?.intValue ?? index, path: (file["path"] as? [Any])?.compactMap { $0 as? String } ?? [],
        size: (file["length"] as? NSNumber)?.int64Value ?? 0)
    }
    let isKnown = !a.list("files").isEmpty
    let facts = TransferFacts(
      name: a.optionalText("name") ?? "", trackerHosts: a.texts("trackers"), size: isKnown ? files.reduce(Int64(0)) { $0 + $1.size } : nil,
      kinds: isKnown ? FileKinds(files.map { (name: $0.path.last ?? "", size: $0.size) }) : nil, isPrivate: a.number("isPrivate")?.boolValue,
      source: a.source())
    let settings = store.categories.all
    var result: JSON.Object
    switch settings.decide(facts) {
    case .category(let id):
      result = ["decision": "category", "category": id]
      if let place = store.categories.place(of: id) { result["save"] = JSON.save(place) }
      if isKnown { result["skipped"] = settings.skipRules(for: id).skipped(files).sorted() }
    case .noCategory:
      result = ["decision": "none"]
      if isKnown { result["skipped"] = settings.skip.skipped(files).sorted() }
    case .undecided: result = ["decision": "undecided"]
    }
    return result
  }
}

extension Arguments {
  /// {"category":"id"} for that one, {"category":""} for none, and nothing for the rules to choose.
  func categoryChoice() -> CategoryChoice {
    guard let id = optionalText("category") else { return .automatic }
    return id.isEmpty ? .noCategory : .category(id)
  }

  /// {"source":{"feed":"id"}} or {"source":{"watchedFolder":"id"}}.
  func source() -> TransferSource {
    guard let value = values["source"] as? JSON.Object else { return .person }
    if let feed = value["feed"] as? String { return .feed(feed) }
    if let folder = value["watchedFolder"] as? String { return .watchedFolder(folder) }
    return .person
  }
}

extension JSON {
  static func batch(_ status: BatchStatus) -> Object {
    object([
      "id": status.id, "total": status.total, "done": status.done, "failures": status.failures, "isFinished": status.isFinished,
      "wasCancelled": status.wasCancelled, "canUndo": status.canUndo, "undoes": status.undoes, "movesFiles": status.movesFiles,
    ])
  }

  static func preview(_ preview: CategoryPreview) -> Object {
    object([
      "id": preview.id.rawValue, "name": preview.name, "current": preview.current, "proposed": preview.proposed, "rule": preview.rule,
      "isByTriedRule": preview.isByTriedRule, "isUndecided": preview.isUndecided, "changes": preview.changes,
    ])
  }

  /// For the snapshot of a transfer.
  static func afterwards(_ status: AfterwardsStatus) -> Object {
    object([
      "step": status.step?.rawValue, "done": status.done, "total": status.total, "progress": status.progress, "isWaiting": status.isWaiting,
      "problems": status.problems, "results": status.results,
    ])
  }

  static func afterwards(_ request: AfterwardsRequest, automation: String?) -> Object {
    let action: String
    switch request.action {
    case .copyToCloud: action = "copyToCloud"
    case .notify: action = "notify"
    case .automation: action = "automation"
    }
    return object([
      "id": request.id.rawValue, "name": request.name, "category": request.category, "step": request.step, "action": action,
      "automation": automation, "path": request.content?.path, "results": request.results, "problems": request.problems,
    ])
  }

  static func save(_ place: SaveLocation) -> Object {
    switch place {
    case .folder(let url): ["folder": url.path]
    case .cloud(let location): ["cloud": ["account": location.account.uuidString, "path": location.path]]
    }
  }
}
