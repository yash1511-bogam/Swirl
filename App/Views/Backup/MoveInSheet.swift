import SwiftUI
import TorrentEngine

/// Transfers from another app: where its folders are here, which of Swirl's categories its categories go into, a
/// preview that looks for every transfer's files, and the import. The other app's files are only read.
struct MoveInSheet: View {
  @Environment(BackupStore.self) private var backups
  @Environment(TorrentStore.self) private var store
  @Environment(\.dismiss) private var dismiss
  let scan: ImportScan

  /// Where the other app's categories go.
  private enum Destination: Hashable {
    case category(String)
    case new
    case label
  }

  @State private var folders: [String: String] = [:]
  @State private var destinations: [String: Destination] = [:]
  @State private var keepsStates = false
  @State private var check: ImportCheck = .quick
  @State private var chosen: Set<TorrentID> = []
  @State private var items: [ImportPreviewItem] = []
  @State private var isLoading = true
  @State private var isLoaded = false
  @State private var report: RestoreReport?
  @State private var problem: String?

  private var options: ImportOptions {
    var options = ImportOptions()
    options.folders = folders.map { FolderMapping(from: $0.key, to: $0.value) }
    for (name, destination) in destinations { if case .category(let id) = destination { options.categories[name] = id } }
    options.categoriesBecomeLabels = true
    options.keepsStates = keepsStates
    options.check = check
    options.only = chosen.count == scan.transfers.count ? nil : chosen
    return options
  }

  private var newItems: [ImportPreviewItem] { items.filter { !$0.isAlreadyHere && chosen.contains($0.id) } }

  var body: some View {
    VStack(spacing: 0) {
      if let report {
        Form {
          Section {
            ReportRows(report: report)
          } header: {
            Text("Moved In")
          } footer: {
            if !keepsStates {
              Text("They came paused, so that \(scan.client.name) can be quit first. Resume them once it’s closed.").foregroundStyle(.secondary)
            }
          }
          if !report.problems.isEmpty {
            Section("Problems") {
              ForEach(report.problems.prefix(50), id: \.self) { Text($0).font(.callout).foregroundStyle(.secondary) }
            }
          }
        }
        .formStyle(.grouped)
      } else {
        Form {
          Section {
            LabeledContent("From", value: scan.client.name)
            LabeledContent("Its folder") {
              Text(scan.folder.path).font(.callout.monospaced()).lineLimit(1).truncationMode(.middle).help(scan.folder.path)
            }
            ForEach(scan.problems.prefix(20), id: \.self) { ProblemLabel(text: $0, isWarning: true) }
          } header: {
            Text("Transfers: \(scan.transfers.count)")
          }
          if !scan.folders.isEmpty {
            Section {
              ForEach(scan.folders, id: \.self) { from in
                FolderMappingRow(from: from, to: Binding(get: { folders[from] }, set: { folders[from] = $0 }))
              }
            } header: {
              Text("Folders")
            } footer: {
              Text("Where \(scan.client.name)’s folders are on this Mac. Files are looked for there, and nothing is copied.").foregroundStyle(.secondary)
            }
          }
          if !scan.categories.isEmpty { categoriesSection }
          Section {
            Toggle("Keep them running as they were", isOn: $keepsStates)
            Picker("Check their files", selection: $check) {
              Text("Quickly").tag(ImportCheck.quick)
              Text("Every Piece").tag(ImportCheck.full)
            }
          } footer: {
            Text(
              keepsStates
                ? "Quit \(scan.client.name) first: two apps must never write the same files."
                : "Everything comes paused, so that \(scan.client.name) can be quit first. Two apps must never write the same files."
            )
            .foregroundStyle(keepsStates ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
          }
          previewSection
          if let work = backups.work, work.kind == .importing { Section { BackupWorkRow(work: work) } }
          if let problem { Section { ProblemLabel(text: problem) } }
        }
        .formStyle(.grouped)
      }
      Divider()
      HStack {
        Spacer()
        if report == nil {
          Button("Cancel", role: .cancel) {
            if backups.work?.kind == .importing { backups.cancel() }
            dismiss()
          }
          .keyboardShortcut(.cancelAction)
          Button("Move In") { moveIn() }
            .keyboardShortcut(.defaultAction)
            .disabled(isLoading || newItems.isEmpty || backups.work != nil)
        } else {
          Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
        }
      }
      .padding()
    }
    .frame(minWidth: 580, idealWidth: 640, minHeight: 540, idealHeight: 700)
    .onAppear(perform: load)
    .task(id: options) { await refresh() }
  }

  private var categoriesSection: some View {
    Section {
      ForEach(scan.categories, id: \.name) { category in
        let same = store.categories.category(named: category.name)
        Picker(
          selection: Binding(get: { destinations[category.name] ?? .label }, set: { destinations[category.name] = $0 })
        ) {
          ForEach(store.categories.categories) { Text($0.name).tag(Destination.category($0.id)) }
          // Swirl's category of the same name is taken otherwise, so there's no other way for it.
          if same == nil {
            if !store.categories.categories.isEmpty { Divider() }
            Text("New Category “\(category.name)”").tag(Destination.new)
            Text("Label “\(category.name)”").tag(Destination.label)
          }
        } label: {
          Text(category.name)
          Text("Transfers: \(category.count)")
        }
      }
    } header: {
      Text("Categories")
    } footer: {
      Text("New categories are made when the transfers move in. Until then, the preview shows them as labels.").foregroundStyle(.secondary)
    }
  }

  private var previewSection: some View {
    Section {
      if isLoading {
        HStack(spacing: 8) {
          ProgressView().controlSize(.small)
          Text("Looking for their files…").foregroundStyle(.secondary)
        }
      } else {
        List {
          ForEach(items) { item in
            Toggle(isOn: Binding(get: { chosen.contains(item.id) }, set: { if $0 { chosen.insert(item.id) } else { chosen.remove(item.id) } })) {
              ImportItemRow(item: item, category: store.categories.category(item.category)?.name)
            }
            .toggleStyle(.checkbox)
            .disabled(item.isAlreadyHere)
          }
        }
        .frame(minHeight: 160, maxHeight: 280)
      }
    } header: {
      HStack {
        Text("Preview")
        Spacer()
        Button("Select All") { chosen = Set(scan.transfers.map(\.id)) }
        Button("Select None") { chosen = [] }
      }
      .buttonStyle(.borderless)
    } footer: {
      let missing = newItems.filter { !$0.filesFound }.count
      Text(
        missing > 0
          ? "Files not found: \(missing). Those transfers start again from the beginning once you resume them. Choose their folder above if it’s elsewhere."
          : "Files that are found are checked before they count."
      )
      .foregroundStyle(.secondary)
    }
  }

  private func load() {
    guard !isLoaded else { return }
    isLoaded = true
    for mapping in backups.suggestedFolders(for: scan) { folders[mapping.from] = mapping.to }
    for category in scan.categories {
      destinations[category.name] = store.categories.category(named: category.name).map { .category($0.id) } ?? .label
    }
    chosen = Set(scan.transfers.map(\.id))
  }

  private func refresh() async {
    try? await Task.sleep(for: .milliseconds(250))
    guard !Task.isCancelled else { return }
    let found = await backups.preview(scan, options: options)
    guard !Task.isCancelled else { return }
    items = found
    isLoading = false
  }

  private func moveIn() {
    var options = options
    let names = destinations.filter { $0.value == .new }.map(\.key)
    for (name, id) in backups.makeCategories(names) { options.categories[name] = id }
    problem = nil
    Task {
      do {
        report = try await backups.importTransfers(scan, options: options)
      } catch {
        if error is CancellationError || (error as? BackupError) == .cancelled { return }
        problem = error.localizedDescription
      }
    }
  }
}

private struct ImportItemRow: View {
  let item: ImportPreviewItem
  let category: String?

  var body: some View {
    VStack(alignment: .leading, spacing: 2) {
      HStack {
        Text(item.name).lineLimit(1).truncationMode(.middle)
        Spacer()
        Text(item.size > 0 ? "\(Format.bytes(item.size)) · \(Format.percent(item.progress))" : Format.percent(item.progress))
          .font(.caption)
          .monospacedDigit()
          .foregroundStyle(.secondary)
      }
      HStack(spacing: 6) {
        if item.isAlreadyHere {
          Label("In Swirl already", systemImage: "checkmark.circle").foregroundStyle(.secondary)
        } else if item.filesFound {
          Label("Files found", systemImage: "checkmark.circle.fill").foregroundStyle(Color.upload)
        } else {
          Label("Files not found", systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
        }
        Text(item.folder).lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary).help(item.folder)
      }
      .font(.caption)
      let tags = [category].compactMap { $0 } + item.labels
      if !tags.isEmpty {
        Text(tags.joined(separator: ", ")).font(.caption).foregroundStyle(.secondary).lineLimit(1)
      }
      ForEach(item.notes.prefix(3), id: \.self) { Text($0).font(.caption).foregroundStyle(.secondary) }
    }
    .accessibilityElement(children: .combine)
  }
}
