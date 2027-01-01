import Accessibility
import SwiftUI
import TorrentEngine

extension View {
  /// The main window's sheets for categories: Move to Category, Edit Transfers and a category's own settings. Their
  /// changes go to the main window's undo manager, so that Edit › Undo puts them back after the sheet is gone.
  func categorySheets() -> some View { modifier(CategorySheets()) }
}

private struct CategorySheets: ViewModifier {
  @Environment(TorrentStore.self) private var store
  @Environment(AppSettings.self) private var settings
  @Environment(\.undoManager) private var undoManager

  func body(content: Content) -> some View {
    @Bindable var store = store
    content.appSheet(item: $store.categorySheet) { sheet in
      switch sheet {
      case .assign(let ids): MoveToCategorySheet(ids: ids, undoManager: undoManager)
      case .change(let ids): EditTransfersSheet(ids: ids, undoManager: undoManager)
      case .edit(let id):
        if let category = store.shownCategories.category(id) {
          // A server's category has its places there.
          let downloads = store.servers?.mirror?.settings.downloadFolder ?? settings.downloadFolder
          CategoryEditor(category: category, isNew: false, downloads: downloads).serverCategoryPlaces()
        }
      }
    }
  }
}

/// Puts the chosen transfers into a category, and if wanted moves them to its place with its settings.
struct MoveToCategorySheet: View {
  @Environment(TorrentStore.self) private var store
  @Environment(\.dismiss) private var dismiss
  let ids: [TorrentID]
  let undoManager: UndoManager?
  @State private var category: String?
  @State private var appliesSettings = true
  @State private var isLoaded = false

  private var chosen: [TorrentSnapshot] {
    let wanted = Set(ids)
    return store.torrents.filter { wanted.contains($0.id) }
  }
  private var target: TransferCategory? { store.shownCategories.category(category) }

  var body: some View {
    VStack(spacing: 0) {
      Form {
        Section {
          Picker("Category", selection: $category) {
            Text("None").tag(String?.none)
            ForEach(store.shownCategories.categories) { category in
              Label { Text(category.name) } icon: { Image(nsImage: CategoryEditor.swatch(category.colour)) }.tag(String?.some(category.id))
            }
          }
          Toggle("Also use its place and settings", isOn: $appliesSettings)
            .disabled(target == nil)
        } header: {
          Text(chosen.count == 1 ? chosen[0].name : String(localized: "Transfers: \(chosen.count)"))
            .lineLimit(1)
            .truncationMode(.middle)
        } footer: {
          Text(note).foregroundStyle(.secondary)
        }
      }
      .formStyle(.grouped)
      Divider()
      HStack {
        Spacer()
        Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
        Button(target != nil && appliesSettings && movesFiles ? "Move" : "Change") { apply() }
          .keyboardShortcut(.defaultAction)
          .disabled(chosen.isEmpty)
      }
      .padding()
    }
    .frame(width: 460)
    .fixedSize(horizontal: false, vertical: true)
    .onAppear {
      guard !isLoaded else { return }
      isLoaded = true
      let current = Set(chosen.map(\.category))
      category = current.count == 1 ? current.first ?? nil : store.shownCategories.categories.first?.id
      if category == nil { category = store.shownCategories.categories.first?.id }
    }
  }

  /// Whether files would move: the category has a folder of its own, and some of them are on this Mac.
  private var movesFiles: Bool {
    guard let target, target.place != nil || target.unfinishedFolder != nil else { return false }
    return chosen.contains { $0.destination == nil }
  }

  private var note: String {
    guard let target else { return String(localized: "They leave their category. Their files and settings stay as they are.") }
    guard appliesSettings else { return String(localized: "Only the category changes. Their files and settings stay as they are.") }
    var lines = [String(localized: "They take its limits, seeding goals and priority.")]
    if movesFiles {
      lines.insert(String(localized: "Their files move to “\(placeName(of: target))”."), at: 0)
      lines.append(String(localized: "If Swirl quits in the middle, the rest move once it opens again. Transfers in the cloud stay there."))
    }
    return lines.joined(separator: " ")
  }

  private func placeName(of category: TransferCategory) -> String {
    switch category.place {
    case .folder(let path)?: FileManager.default.displayName(atPath: path)
    case .cloud(let text)?: CloudLocation(text: text).flatMap { store.cloud?.title(of: $0) } ?? category.name
    case nil: category.unfinishedFolder.map { FileManager.default.displayName(atPath: $0) } ?? category.name
    }
  }

  private func apply() {
    let ids = chosen.map(\.id)
    let category = category
    let applies = appliesSettings && category != nil
    let name = target.map { String(localized: "Move to “\($0.name)”") } ?? String(localized: "Take Out of the Category")
    CategoryBatches.run(name, undoManager, store.shownCategories) { await $0.assign(ids, to: category, appliesSettings: applies) }
    dismiss()
  }
}

/// Changes several things of many transfers at once: their category, labels, priority, limits, seeding goals, order of
/// pieces and folder. What's left as it is stays as each transfer has it.
struct EditTransfersSheet: View {
  @Environment(TorrentStore.self) private var store
  @Environment(\.dismiss) private var dismiss
  let ids: [TorrentID]
  let undoManager: UndoManager?

  private enum CategoryChange: Hashable {
    case keep, none
    case category(String)
  }

  @State private var category: CategoryChange = .keep
  @State private var appliesSettings = false
  @State private var adding: [String] = []
  @State private var removing: Set<String> = []
  @State private var priority: TransferPriority?
  @State private var changesLimits = false
  @State private var limitsDownload = false
  @State private var limitsUpload = false
  @State private var downloadKB = 1_000
  @State private var uploadKB = 100
  @State private var changesGoals = false
  @State private var hasRatio = true
  @State private var ratio = 2.0
  @State private var hasTime = false
  @State private var hours = 24
  @State private var sequential: Bool?
  @State private var folder: URL?

  private var chosen: [TorrentSnapshot] {
    let wanted = Set(ids)
    return store.torrents.filter { wanted.contains($0.id) }
  }
  private var labels: [String] { Array(Set(chosen.flatMap(\.labels))).sorted { $0.localizedStandardCompare($1) == .orderedAscending } }

  var body: some View {
    VStack(spacing: 0) {
      Form {
        Section {
          Picker("Category", selection: $category) {
            Text("No Change").tag(CategoryChange.keep)
            Divider()
            Text("None").tag(CategoryChange.none)
            ForEach(store.shownCategories.categories) { Text($0.name).tag(CategoryChange.category($0.id)) }
          }
          if case .category = category {
            Toggle("Also use its place and settings", isOn: $appliesSettings)
          }
        } header: {
          Text("Transfers: \(chosen.count)")
        }
        Section("Labels") {
          ListField(title: "Add labels", prompt: Text("Linux ISOs"), values: $adding)
          ForEach(labels, id: \.self) { label in
            Toggle(
              "Remove “\(label)”",
              isOn: Binding(get: { removing.contains(label) }, set: { if $0 { removing.insert(label) } else { removing.remove(label) } }))
          }
        }
        Section("Options") {
          Picker("Priority", selection: $priority) {
            Text("No Change").tag(TransferPriority?.none)
            Divider()
            ForEach(TransferPriority.ordered) { Text($0.title).tag(TransferPriority?.some($0)) }
          }
          Picker("Download sequentially", selection: $sequential) {
            Text("No Change").tag(Bool?.none)
            Divider()
            Text("On").tag(Bool?.some(true))
            Text("Off").tag(Bool?.some(false))
          }
          Toggle("Change speed limits", isOn: $changesLimits)
          if changesLimits {
            Toggle("Limit download speed", isOn: $limitsDownload)
            if limitsDownload { SpeedField(title: "Download", value: $downloadKB) }
            Toggle("Limit upload speed", isOn: $limitsUpload)
            if limitsUpload { SpeedField(title: "Upload", value: $uploadKB) }
          }
          Toggle("Change seeding goals", isOn: $changesGoals)
          if changesGoals {
            Toggle("Stop at a ratio", isOn: $hasRatio)
            if hasRatio {
              LabeledContent("Ratio") {
                TextField("Ratio", value: Binding(get: { ratio }, set: { ratio = min(max($0, 0.1), 1_000) }), format: .number.precision(.fractionLength(1...2)))
                  .labelsHidden()
                  .multilineTextAlignment(.trailing)
                  .frame(width: 70)
              }
            }
            Toggle("Stop after a time", isOn: $hasTime)
            if hasTime { Stepper("Hours: \(hours)", value: $hours, in: 1...(24 * 365)) }
          }
        }
        Section {
          LabeledContent("Folder") {
            HStack {
              Text(folder.map { FileManager.default.displayName(atPath: $0.path) } ?? String(localized: "No Change"))
                .lineLimit(1)
                .truncationMode(.middle)
                .foregroundStyle(.secondary)
                .help(folder?.path ?? "")
              Menu("Choose") {
                Button("No Change") { folder = nil }
                Button("Choose Folder…", systemImage: "folder") { chooseFolder() }
              }
              .fixedSize()
              .accessibilityLabel("Choose a folder for their files")
            }
          }
        } footer: {
          Text(
            changesLimits && !limitsDownload && !limitsUpload
              ? "They’ll have no speed limits of their own. Transfers in the cloud keep their place."
              : "Moving files goes on after Swirl was quit in the middle. Transfers in the cloud keep their place."
          )
          .foregroundStyle(.secondary)
        }
      }
      .formStyle(.grouped)
      Divider()
      HStack {
        Spacer()
        Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
        Button("Change") { apply() }
          .keyboardShortcut(.defaultAction)
          .disabled(change.isEmpty || chosen.isEmpty)
      }
      .padding()
    }
    .frame(minWidth: 480, idealWidth: 520, minHeight: 480, idealHeight: 620)
  }

  private var change: TransferChange {
    var change = TransferChange()
    switch category {
    case .keep: break
    case .none: change.category = .noCategory
    case .category(let id): change.category = .category(id, appliesSettings: appliesSettings)
    }
    change.addLabels = adding
    change.removeLabels = labels.filter { removing.contains($0) }
    change.priority = priority
    if changesLimits {
      change.limits = TransferLimits(download: limitsDownload ? max(downloadKB, 1) * 1024 : nil, upload: limitsUpload ? max(uploadKB, 1) * 1024 : nil)
    }
    if changesGoals { change.seeding = SeedingGoals(ratio: hasRatio ? ratio : nil, minutes: hasTime ? hours * 60 : nil) }
    change.sequential = sequential
    change.folder = folder?.path
    return change
  }

  private func chooseFolder() {
    if let folders = store.serverFolders {
      let message = String(localized: "Choose a new location for the downloaded files.")
      if let path = ServerFolderPrompt.ask(folders, message: message, start: folder?.path ?? chosen.first?.savePath) {
        folder = URL(filePath: path, directoryHint: .isDirectory)
      }
      return
    }
    let start = folder ?? chosen.first.map { URL(filePath: $0.savePath, directoryHint: .isDirectory) } ?? FolderAccess.defaultDownloadsFolder
    if let url = FolderAccess.choose(startingAt: start, message: String(localized: "Choose a new location for the downloaded files.")) { folder = url }
  }

  private func apply() {
    let ids = chosen.map(\.id)
    let change = change
    CategoryBatches.run(String(localized: "Edit Transfers"), undoManager, store.shownCategories) { await $0.change(ids, change) }
    dismiss()
  }
}

/// How far a change to many transfers got, in the bar below the list, with Stop while it's under way and Undo once
/// it's done. One that was started on this Mac stays a few seconds after it's done, or until its problems were read.
struct BatchCapsule: View {
  @Environment(TorrentStore.self) private var store
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @State private var hidden: Set<String> = []
  @State private var showsProblems = false

  private var shown: BatchStatus? {
    let batches = store.shownCategories.batches.filter { !hidden.contains($0.id) }
    if let running = batches.last(where: { !$0.isFinished }) { return running }
    return batches.last { batch in
      batch.isFinished && (CategoryBatches.find(batch.id) != nil || batch.undoes.flatMap(CategoryBatches.find) != nil)
    }
  }

  var body: some View {
    Group {
      if let batch = shown {
        content(batch)
          .padding(.horizontal, 16)
          .frame(height: PanelMetrics.barHeight)
          .fixedSize()
          .raisedGlass(in: .capsule, isInteractive: true)
          .transition(.opacity)
          .task(id: "\(batch.id)\(batch.isFinished)") {
            guard batch.isFinished else { return }
            AccessibilityNotification.Announcement(summary(of: batch)).post()
            guard batch.failures.isEmpty else { return }
            try? await Task.sleep(for: .seconds(8))
            hidden.insert(batch.id)
          }
      }
    }
    .animation(reduceMotion ? nil : .smooth, value: shown?.id)
    .animation(reduceMotion ? nil : .smooth, value: shown?.isFinished)
  }

  @ViewBuilder private func content(_ batch: BatchStatus) -> some View {
    HStack(spacing: 10) {
      if batch.isFinished {
        Image(systemName: batch.failures.isEmpty ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
          .foregroundStyle(batch.failures.isEmpty ? Color.upload : Color.orange)
          .accessibilityHidden(true)
        Text(summary(of: batch))
          .font(.callout)
          .lineLimit(1)
        if !batch.failures.isEmpty {
          Button("Why?") { showsProblems = true }
            .buttonStyle(.link)
            .popover(isPresented: $showsProblems, arrowEdge: .top) { problems(batch) }
        }
        if batch.canUndo, batch.undoes == nil, let started = CategoryBatches.find(batch.id), !started.isUndone {
          Button("Undo") { CategoryBatches.undoNow(batch.id, store.shownCategories) }
            .help("Undo \(started.name)")
        }
        Button("Close", systemImage: "xmark.circle.fill") { hidden.insert(batch.id) }
          .labelStyle(.iconOnly)
          .buttonStyle(.plain)
          .foregroundStyle(.secondary)
          .help("Close")
      } else {
        ProgressView(value: batch.fraction)
          .progressViewStyle(.circular)
          .controlSize(.small)
          .accessibilityHidden(true)
        Text(progress(of: batch))
          .font(.callout)
          .monospacedDigit()
          .lineLimit(1)
          .contentTransition(.numericText())
        Button("Stop", systemImage: "stop.circle.fill") {
          let categories = store.shownCategories
          Task { await categories.cancel(batch.id) }
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.plain)
        .foregroundStyle(.secondary)
        .help("Stop after the transfer it’s at. What’s done can be undone.")
      }
    }
    .accessibilityElement(children: .contain)
    .accessibilityLabel(batch.isFinished ? summary(of: batch) : progress(of: batch))
  }

  private func progress(of batch: BatchStatus) -> String {
    if batch.undoes != nil { return String(localized: "Undoing: \(batch.done) of \(batch.total)") }
    if batch.movesFiles { return String(localized: "Moving files: \(batch.done) of \(batch.total)") }
    return String(localized: "Changing transfers: \(batch.done) of \(batch.total)")
  }

  private func summary(of batch: BatchStatus) -> String {
    let changed = batch.done - batch.failures.count
    if batch.wasCancelled { return String(localized: "Stopped after \(changed) of \(batch.total)") }
    if !batch.failures.isEmpty { return String(localized: "\(changed) changed, \(batch.failures.count) not") }
    if batch.undoes != nil { return String(localized: "Undone: \(changed)") }
    return String(localized: "Done: \(changed)")
  }

  private func problems(_ batch: BatchStatus) -> some View {
    let names = Dictionary(store.torrents.map { ($0.id.rawValue, $0.name) }, uniquingKeysWith: { first, _ in first })
    return ScrollView {
      VStack(alignment: .leading, spacing: 8) {
        ForEach(batch.failures.sorted { $0.key < $1.key }, id: \.key) { id, message in
          VStack(alignment: .leading, spacing: 2) {
            Text(names[id] ?? String(localized: "A removed transfer")).font(.callout.weight(.medium)).lineLimit(1).truncationMode(.middle)
            Text(message).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
          }
          .accessibilityElement(children: .combine)
        }
      }
      .padding(14)
    }
    .frame(width: 320)
    .frame(maxHeight: 280)
  }
}
