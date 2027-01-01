import SwiftUI
import TorrentEngine

extension View {
  /// The sheets for categories over the tabs, which `TorrentStore.categorySheet` asks for: Edit Transfers for one or many at
  /// once, and a category's own page.
  func transferEditSheets() -> some View { modifier(TransferEditSheets()) }
}

private struct TransferEditSheets: ViewModifier {
  @Environment(TorrentStore.self) private var store

  func body(content: Content) -> some View {
    @Bindable var store = store
    content.sheet(item: $store.categorySheet) { sheet in
      switch sheet {
      case .assign(let ids), .change(let ids): EditTransfersScreen(ids: ids)
      case .edit(let id): CategorySheetPage(id: id)
      }
    }
  }
}

/// What Edit Transfers is set to change. What's left at No Change stays as each transfer has it.
struct TransferEdit: Equatable {
  enum CategoryChoice: Hashable {
    case keep, noCategory
    case category(String)
  }

  enum LabelChoice: Hashable { case keep, add, remove }

  var category = CategoryChoice.keep
  /// Only the category changes unless this is on, so that nothing moves without being asked to.
  var appliesSettings = false
  var labels: [String: LabelChoice] = [:]
  var priority: TransferPriority?
  var sequential: Bool?
  var changesLimits = false
  var limitsDownload = false
  var limitsUpload = false
  var downloadKB = 1_000
  var uploadKB = 100
  var changesGoals = false
  var hasRatio = true
  var ratio = 2.0
  var hasTime = false
  var hours = 24
  /// A folder on this device, or on the server that's shown, for their files.
  var folder: String?

  var adding: [String] { labels.filter { $0.value == .add }.map(\.key).sorted { $0.localizedStandardCompare($1) == .orderedAscending } }
  var removing: [String] { labels.filter { $0.value == .remove }.map(\.key).sorted { $0.localizedStandardCompare($1) == .orderedAscending } }

  var change: TransferChange {
    var change = TransferChange()
    switch category {
    case .keep: break
    case .noCategory: change.category = CategoryAssignment.noCategory
    case .category(let id): change.category = CategoryAssignment.category(id, appliesSettings: appliesSettings)
    }
    change.addLabels = adding
    change.removeLabels = removing
    change.priority = priority
    change.sequential = sequential
    if let limits { change.limits = limits }
    if let goals { change.seeding = goals }
    change.folder = folder
    return change
  }

  var limits: TransferLimits? {
    guard changesLimits else { return nil }
    return TransferLimits(download: limitsDownload ? Self.bytes(downloadKB) : nil, upload: limitsUpload ? Self.bytes(uploadKB) : nil)
  }

  /// Neither number is no goal at all: they share for as long as they run.
  var goals: SeedingGoals? {
    guard changesGoals else { return nil }
    return SeedingGoals(ratio: hasRatio ? min(max(ratio, 0.1), 1_000) : nil, minutes: hasTime ? min(max(hours, 1), 24 * 365) * 60 : nil)
  }

  /// Kilobytes per second as the engine keeps them, in bytes, within what it takes.
  static func bytes(_ kilobytes: Int) -> Int { min(max(kilobytes, 1), 10_000_000) * 1024 }
}

/// Edit Transfers, like the Mac's sheet: the category of one or many transfers, with or without its place and settings,
/// their labels, priority, order of pieces, speed limits, seeding goals and folder, all at once. What Changes says before
/// anything happens what would change, and for how many. It runs as one batch in the engine, on the paired server while one
/// is shown: the sheet follows it with Stop, then says what changed, what didn't and why, with Undo. Closed while it runs,
/// a toast goes on following it.
struct EditTransfersScreen: View {
  @Environment(TorrentStore.self) private var store
  @Environment(Navigator.self) private var navigator
  @Environment(\.dismiss) private var dismiss
  let ids: [TorrentID]
  @State private var edit = TransferEdit()
  /// The batch that was started, and the categories it belongs to: this device's, or the server's that was shown then.
  @State private var started: (id: String, categories: CategoryStore)?
  @State private var isStarting = false
  @State private var isNaming = false
  @State private var newLabel = ""

  private var chosen: [TorrentSnapshot] {
    let wanted = Set(ids)
    return store.torrents.filter { wanted.contains($0.id) }
  }

  var body: some View {
    NavigationStack {
      Group {
        if let started {
          BatchFollower(batch: started.id, categories: started.categories, total: chosen.count)
        } else {
          form
        }
      }
      .navigationTitle("Edit Transfers")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          if started == nil { Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction) }
        }
        ToolbarItem(placement: .confirmationAction) { confirmation }
      }
    }
    // A server's folders are typed, and its connections are the ones shown.
    .serverCategoryPlaces()
    .interactiveDismissDisabled(started == nil && edit != TransferEdit())
    .onDisappear { handOver() }
  }

  @ViewBuilder private var confirmation: some View {
    if started != nil {
      Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
    } else if isStarting {
      ProgressView()
    } else {
      Button("Change") { start() }
        .keyboardShortcut(.defaultAction)
        .disabled(edit.change.isEmpty || chosen.isEmpty || refusal != nil)
    }
  }

  private var form: some View {
    let chosen = chosen
    return SettingsForm {
      if let refusal { Section { NoticeLabel(text: refusal) } }
      categorySection(chosen)
      labelSection(chosen)
      Section {
        Picker("Priority", selection: $edit.priority) {
          Text("No Change").tag(TransferPriority?.none)
          ForEach(TransferPriority.ordered) { Label($0.title, systemImage: $0.symbol).tag(TransferPriority?.some($0)) }
        }
        Picker("Download Sequentially", selection: $edit.sequential) {
          Text("No Change").tag(Bool?.none)
          Text("On").tag(Bool?.some(true))
          Text("Off").tag(Bool?.some(false))
        }
      }
      limitSection
      goalSection
      Section {
        FolderChoiceRow(title: "Move Files To", none: String(localized: "No Change"), path: $edit.folder)
      } footer: {
        Text("Moving files goes on after Swirl was quit in the middle. Transfers in the cloud keep their place.")
      }
      previewSection(chosen)
    }
    .alert("New Label", isPresented: $isNaming) {
      TextField("Label Name", text: $newLabel, prompt: Text("Linux ISOs"))
      Button("Add") {
        // The engine keeps a label's first hundred characters.
        let name = String(newLabel.trimmingCharacters(in: .whitespacesAndNewlines).prefix(100))
        if !name.isEmpty { edit.labels[name] = .add }
        newLabel = ""
      }
      Button("Cancel", role: .cancel) { newLabel = "" }
    }
  }

  private func categorySection(_ chosen: [TorrentSnapshot]) -> some View {
    Section {
      Picker("Category", selection: $edit.category) {
        Text("No Change").tag(TransferEdit.CategoryChoice.keep)
        Text("No Category").tag(TransferEdit.CategoryChoice.noCategory)
        ForEach(store.shownCategories.categories) { Text($0.name).tag(TransferEdit.CategoryChoice.category($0.id)) }
      }
      if case .category = edit.category {
        Toggle("Also use its place and settings", isOn: $edit.appliesSettings.animation(Motion.considerate(Motion.regular)))
      }
    } header: {
      Text(chosen.count == 1 ? chosen[0].name : String(localized: "Transfers: \(chosen.count)"))
        .lineLimit(2)
        .truncationMode(.middle)
    } footer: {
      if let note = categoryNote { Text(note) }
    }
  }

  private var categoryNote: String? {
    switch edit.category {
    case .keep: return nil
    case .noCategory: return String(localized: "They leave their category. Their files and settings stay as they are.")
    case .category(let id):
      guard edit.appliesSettings else { return String(localized: "Only the category changes. Their files and settings stay as they are.") }
      var lines = [String(localized: "They take its limits, seeding goals and priority.")]
      if let folder = movingFolder(store.shownCategories.category(id)) { lines.insert(String(localized: "Their files move to “\(folderName(folder))”."), at: 0) }
      return lines.joined(separator: " ")
    }
  }

  /// Every label there is, and the new ones, each with what happens to it.
  private func labelSection(_ chosen: [TorrentSnapshot]) -> some View {
    let names = Set(store.labels.map(\.name)).union(edit.labels.keys).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    return Section {
      ForEach(names, id: \.self) { name in
        let count = chosen.filter { $0.labels.contains(name) }.count
        Picker(selection: Binding { edit.labels[name] ?? .keep } set: { edit.labels[name] = $0 == .keep ? nil : $0 }) {
          Text("No Change").tag(TransferEdit.LabelChoice.keep)
          Text("Add").tag(TransferEdit.LabelChoice.add)
          Text("Remove").tag(TransferEdit.LabelChoice.remove)
        } label: {
          VStack(alignment: .leading, spacing: 2) {
            Text(name)
            Text("\(count) of \(chosen.count)").font(.footnote).foregroundStyle(.secondary)
          }
        }
      }
      Button("New Label…", systemImage: "plus") {
        newLabel = ""
        isNaming = true
      }
    } header: {
      Text("Labels")
    }
  }

  private var limitSection: some View {
    Section {
      Toggle("Change speed limits", isOn: $edit.changesLimits.animation(Motion.considerate(Motion.regular)))
      if edit.changesLimits {
        Toggle("Limit download speed", isOn: $edit.limitsDownload.animation(Motion.considerate(Motion.regular)))
        if edit.limitsDownload { KilobyteRow(title: "Download Limit", value: $edit.downloadKB) }
        Toggle("Limit upload speed", isOn: $edit.limitsUpload.animation(Motion.considerate(Motion.regular)))
        if edit.limitsUpload { KilobyteRow(title: "Upload Limit", value: $edit.uploadKB) }
      }
    } header: {
      Text("Speed")
    }
  }

  private var goalSection: some View {
    Section {
      Toggle("Change seeding goals", isOn: $edit.changesGoals.animation(Motion.considerate(Motion.regular)))
      if edit.changesGoals {
        Toggle("Stop Seeding at Ratio", isOn: $edit.hasRatio)
        if edit.hasRatio {
          Stepper(value: $edit.ratio.felt, in: 0.1...20, step: 0.1) {
            LabeledContent("Ratio", value: edit.ratio.formatted(.number.precision(.fractionLength(1...2))))
          }
        }
        Toggle("Stop Seeding After a Time", isOn: $edit.hasTime)
        if edit.hasTime { Stepper("\(edit.hours) hours", value: $edit.hours.felt, in: 1...720) }
      }
    } header: {
      Text("Seeding Goals")
    }
  }

  // MARK: What changes

  private struct Line: Identifiable {
    let id: String
    let title: String
    let changes: Int
  }

  @ViewBuilder private func previewSection(_ chosen: [TorrentSnapshot]) -> some View {
    let lines = preview(chosen)
    if !lines.isEmpty {
      Section("What Changes") {
        ForEach(lines) { line in
          VStack(alignment: .leading, spacing: 2) {
            Text(line.title)
            Text("Changes: \(line.changes) of \(chosen.count)").font(.footnote).foregroundStyle(.secondary)
          }
          .accessibilityElement(children: .combine)
        }
      }
    }
  }

  /// What each part of the change would do to the transfers as they are now, for how many of them it's a change.
  private func preview(_ chosen: [TorrentSnapshot]) -> [Line] {
    let none = String(localized: "None")
    var lines: [Line] = []
    switch edit.category {
    case .keep: break
    case .noCategory:
      lines.append(Line(id: "category", title: pair(String(localized: "Category"), String(localized: "No Category")), changes: chosen.filter { $0.category != nil }.count))
    case .category(let id):
      let category = store.shownCategories.category(id)
      let name = category?.name ?? String(localized: "Removed Category")
      // With its settings, every one of them takes them again.
      let changes = edit.appliesSettings ? chosen.count : chosen.filter { $0.category != id }.count
      lines.append(Line(id: "category", title: pair(String(localized: "Category"), name), changes: changes))
      if edit.appliesSettings, edit.folder == nil, let folder = movingFolder(category) {
        let moving = chosen.filter { torrent in torrent.destination == nil && target(of: torrent, in: category).map { !Self.isSame($0, torrent.savePath) } ?? false }.count
        lines.append(Line(id: "place", title: String(localized: "Their files move to “\(folderName(folder))”."), changes: moving))
      }
    }
    let adding = edit.adding, removing = edit.removing
    if !adding.isEmpty {
      lines.append(Line(id: "add", title: pair(String(localized: "Add"), adding.joined(separator: ", ")), changes: chosen.filter { torrent in adding.contains { !torrent.labels.contains($0) } }.count))
    }
    if !removing.isEmpty {
      lines.append(
        Line(id: "remove", title: pair(String(localized: "Remove"), removing.joined(separator: ", ")), changes: chosen.filter { torrent in removing.contains { torrent.labels.contains($0) } }.count))
    }
    if let priority = edit.priority {
      lines.append(Line(id: "priority", title: pair(String(localized: "Priority"), priority.title), changes: chosen.filter { $0.priority != priority }.count))
    }
    if let sequential = edit.sequential {
      lines.append(
        Line(
          id: "sequential", title: pair(String(localized: "Download Sequentially"), sequential ? String(localized: "On") : String(localized: "Off")),
          changes: chosen.filter { $0.isSequential != sequential }.count))
    }
    if let limits = edit.limits {
      let words = [
        pair(String(localized: "Download Limit"), limits.download.map { Format.rate(Double($0)) } ?? none),
        pair(String(localized: "Upload Limit"), limits.upload.map { Format.rate(Double($0)) } ?? none),
      ]
      lines.append(Line(id: "limits", title: words.joined(separator: " · "), changes: chosen.filter { $0.downloadLimit != limits.download || $0.uploadLimit != limits.upload }.count))
    }
    if let goals = edit.goals {
      let parts = [
        goals.ratio.map { pair(String(localized: "Ratio"), $0.formatted(.number.precision(.fractionLength(1...2)))) },
        goals.minutes.map { String(localized: "\($0 / 60) hours") },
      ].compactMap(\.self)
      lines.append(
        Line(
          id: "goals", title: pair(String(localized: "Seeding Goals"), parts.isEmpty ? none : parts.joined(separator: " · ")),
          changes: chosen.filter { $0.ratioLimit != goals.ratio || $0.seedTimeLimitMinutes != goals.minutes }.count))
    }
    if let folder = edit.folder {
      // Transfers in the cloud keep their place.
      lines.append(
        Line(
          id: "folder", title: pair(String(localized: "Move Files To"), folderName(folder)),
          changes: chosen.filter { $0.destination == nil && !Self.isSame(folder, $0.savePath) }.count))
    }
    return lines
  }

  /// The folder a category moves files to when its settings come along: its own place, or its folder for unfinished files.
  private func movingFolder(_ category: TransferCategory?) -> String? {
    guard let category else { return nil }
    if case .folder(let path)? = category.place { return path }
    return category.unfinishedFolder
  }

  /// Where a transfer's files go with a category's settings: unfinished ones wait in its folder for them, if it has one.
  private func target(of torrent: TorrentSnapshot, in category: TransferCategory?) -> String? {
    guard let category else { return nil }
    var place: String?
    if case .folder(let path)? = category.place { place = path }
    return torrent.isComplete ? place : category.unfinishedFolder ?? place
  }

  private static func isSame(_ a: String, _ b: String) -> Bool {
    URL(filePath: a, directoryHint: .isDirectory).standardizedFileURL.path == URL(filePath: b, directoryHint: .isDirectory).standardizedFileURL.path
  }

  private func folderName(_ path: String) -> String { FilesApp.name(of: URL(filePath: path, directoryHint: .isDirectory)) }

  private func pair(_ title: String, _ value: String) -> String { CategoryWords.pair(title, value) }

  // MARK: Doing it

  /// Why the server that's shown takes no such change from this device, if it doesn't.
  private var refusal: String? {
    guard store.remote != nil, let lists = store.servers?.mirror?.lists else { return nil }
    if !lists.link.allows("category.change") { return String(localized: "Changing it from here needs the right to control on the server.") }
    if !lists.canMoveTransfers { return ServerLinkError.olderServer.localizedDescription }
    return nil
  }

  private func start() {
    let ids = chosen.map(\.id), change = edit.change, categories = store.shownCategories
    guard !ids.isEmpty, !change.isEmpty, !isStarting else { return }
    isStarting = true
    Haptics.play(.tick)
    Task {
      let batch = await categories.change(ids, change)
      isStarting = false
      // A server that refused says why itself, and the choices stay as they are.
      guard !batch.isEmpty else { return Haptics.play(.failure) }
      Motion.run { started = (batch, categories) }
    }
  }

  /// A batch that's still under way when the sheet goes is followed by a toast, which offers Undo once it's done.
  private func handOver() {
    guard let started, started.categories === store.shownCategories,
      let status = started.categories.batches.first(where: { $0.id == started.id }), !status.isFinished
    else { return }
    let store = store, navigator = navigator
    Task {
      await CategoryMoves.follow(started.id, store: store, navigator: navigator, done: String(localized: "Transfers changed"), work: .changing) { status in
        status.movesFiles ? String(localized: "Moving files: \(status.done) of \(status.total)") : String(localized: "Changing: \(status.done) of \(status.total)")
      }
    }
  }
}

/// How far a change to many transfers got, with Stop, and then what changed, what didn't and why, with Undo.
private struct BatchFollower: View {
  @Environment(TorrentStore.self) private var store
  @Environment(Navigator.self) private var navigator
  @Environment(\.dismiss) private var dismiss
  let batch: String
  let categories: CategoryStore
  /// How many it was started with, until the engine says.
  let total: Int

  var body: some View {
    let status = categories.batches.first { $0.id == batch }
    SettingsForm {
      Section {
        VStack(alignment: .leading, spacing: 10) {
          Text(title(status)).font(.headline).monospacedDigit()
          if status?.isFinished != true { ProgressView(value: status?.fraction ?? 0).accessibilityHidden(true) }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
        if let status {
          if !status.isFinished {
            Button("Stop", systemImage: "stop.circle") {
              Haptics.play(.tick)
              let categories = categories, batch = batch
              Task { await categories.cancel(batch) }
            }
          } else if status.canUndo, status.done > status.failures.count, categories === store.shownCategories {
            Button("Undo", systemImage: "arrow.uturn.backward") {
              Haptics.play(.tick)
              CategoryMoves.undo(batch, store: store, navigator: navigator)
              dismiss()
            }
            .keyboardShortcut("z", modifiers: .command)
          }
        }
      } footer: {
        if status?.isFinished != true { Text("It goes on if you close this.") }
      }
      if let status, !status.failures.isEmpty {
        Section {
          ForEach(failures(status)) { failure in
            VStack(alignment: .leading, spacing: 2) {
              Text(failure.name).lineLimit(3).truncationMode(.middle)
              Text(failure.reason).font(.footnote).foregroundStyle(.secondary)
            }
            .accessibilityElement(children: .combine)
          }
        } header: {
          Text("Not changed: \(status.failures.count)")
        }
      }
    }
    .onChange(of: status?.isFinished == true) { _, isFinished in
      guard isFinished, let status else { return }
      Haptics.play(status.failures.isEmpty ? .success : .failure)
      UIAccessibility.post(notification: .announcement, argument: title(status))
    }
  }

  private func title(_ status: BatchStatus?) -> String {
    guard let status else { return String(localized: "Changing: \(0) of \(total)") }
    let changed = max(status.done - status.failures.count, 0)
    if !status.isFinished {
      return status.movesFiles
        ? String(localized: "Moving files: \(status.done) of \(status.total)") : String(localized: "Changing: \(status.done) of \(status.total)")
    }
    if status.wasCancelled { return String(localized: "Stopped after \(changed) of \(status.total)") }
    if !status.failures.isEmpty { return String(localized: "\(changed) changed, \(status.failures.count) not") }
    return String(localized: "Transfers changed: \(changed)")
  }

  private struct Failure: Identifiable {
    let id: String
    let name: String
    let reason: String
  }

  /// Every one that didn't change, by name, with the reason.
  private func failures(_ status: BatchStatus) -> [Failure] {
    let names = Dictionary(store.torrents.map { ($0.id.rawValue, $0.name) }, uniquingKeysWith: { first, _ in first })
    return status.failures.map { Failure(id: $0.key, name: names[$0.key] ?? String(localized: "Transfer"), reason: $0.value) }
      .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
  }
}

/// A category's page in a sheet of its own.
private struct CategorySheetPage: View {
  @Environment(TorrentStore.self) private var store
  @Environment(\.dismiss) private var dismiss
  let id: String

  var body: some View {
    NavigationStack {
      if let category = store.shownCategories.category(id) {
        CategoryEditor(category: category)
          .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
      }
    }
    .serverCategoryPlaces()
    // One that was removed meanwhile has no page.
    .task { if store.shownCategories.category(id) == nil { dismiss() } }
  }
}
