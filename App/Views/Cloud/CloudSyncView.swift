import CloudStorage
import SwiftUI

/// Folders on this Mac kept in step with folders of one connection, in one direction, and the preview of what a sync
/// would do.
struct CloudSyncSheet: View {
  @Environment(CloudSync.self) private var sync
  @Environment(CloudStore.self) private var cloud
  @Environment(\.dismiss) private var dismiss
  let location: CloudLocation
  @State private var isAdding = false
  @State private var previewing: UUID?

  private var pairs: [SyncPair] { sync.pairs.filter { $0.cloud.account == location.account } }

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      Text("Keep Folders in Step").font(.headline).accessibilityAddTraits(.isHeader).padding(14)
      Divider()
      Group {
        if pairs.isEmpty {
          ContentUnavailableView(
            "No Folders Kept in Step", systemImage: "arrow.triangle.2.circlepath",
            description: Text("Copy what’s new in a folder on this Mac to the cloud, or the other way, by hand or on a schedule."))
        } else {
          List(pairs) { pair in SyncPairRow(pair: pair) { previewing = pair.id } }.scrollContentBackground(.hidden)
        }
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity)
      Divider()
      HStack {
        Button("Add Folder…", systemImage: "plus") { isAdding = true }
        Spacer()
        Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
      }
      .padding(14)
    }
    .frame(width: 560, height: 460)
    .appSheet(isPresented: $isAdding) { AddSyncSheet(location: location) }
    .appSheet(item: Binding(get: { previewing.map(PreviewID.init) }, set: { previewing = $0?.id })) { SyncPreviewSheet(id: $0.id) }
  }

  private struct PreviewID: Identifiable { let id: UUID }
}

private struct SyncPairRow: View {
  @Environment(CloudSync.self) private var sync
  @Environment(CloudStore.self) private var cloud
  let pair: SyncPair
  let preview: () -> Void

  var body: some View {
    VStack(alignment: .leading, spacing: 6) {
      HStack(alignment: .firstTextBaseline) {
        Image(systemName: pair.direction == .upload ? "arrow.up.circle" : "arrow.down.circle").foregroundStyle(.secondary).accessibilityHidden(true)
        VStack(alignment: .leading, spacing: 2) {
          Text(pair.direction == .upload ? "\(pair.name) → \(cloud.title(of: pair.cloud))" : "\(cloud.title(of: pair.cloud)) → \(pair.name)")
            .lineLimit(1).truncationMode(.middle)
          Text(pair.schedule.title).font(.caption).foregroundStyle(.secondary)
        }
        Spacer()
        if sync.isRunning(pair.id) {
          Button("Stop", systemImage: "stop.circle") { sync.cancel(pair.id) }.labelStyle(.iconOnly).help("Stop")
        } else {
          Button("Preview…", action: preview)
          Menu("More", systemImage: "ellipsis.circle") {
            Toggle("Replace Files That Changed", isOn: option(\.replacesChanged))
            Toggle("Delete What’s Deleted", isOn: option(\.mirrorsDeletions))
            Toggle("Include Hidden Files", isOn: option(\.includesHidden))
            Picker("Schedule", selection: Binding(get: { pair.schedule }, set: { sync.update(pair.id, schedule: $0) })) {
              ForEach(SyncPair.Schedule.allCases) { Text($0.title).tag($0) }
            }
            Divider()
            Button("Stop Keeping in Step", role: .destructive) { sync.remove(pair.id) }
          }
          .labelStyle(.iconOnly)
          .menuIndicator(.hidden)
          .fixedSize()
          .help("More")
        }
      }
      if let progress = sync.progress[pair.id] {
        ProgressView(value: progress.fraction) {
          Text(progress.current ?? "").font(.caption).lineLimit(1).truncationMode(.middle)
        }
        .accessibilityValue(Text("\(progress.done) of \(progress.total)"))
      } else if let result = pair.lastResult {
        Text(result).font(.caption).foregroundStyle(pair.lastFailed ? .red : .secondary).fixedSize(horizontal: false, vertical: true)
      }
    }
    .padding(.vertical, 4)
    .accessibilityElement(children: .contain)
  }

  private func option(_ key: WritableKeyPath<SyncOptions, Bool>) -> Binding<Bool> {
    Binding(get: { pair.options[keyPath: key] }) { value in
      var options = pair.options
      options[keyPath: key] = value
      sync.update(pair.id, options: options)
    }
  }
}

/// A folder on this Mac, which way, what may happen, and when.
private struct AddSyncSheet: View {
  @Environment(TorrentStore.self) private var store
  @Environment(CloudSync.self) private var sync
  @Environment(CloudStore.self) private var cloud
  @Environment(AppSettings.self) private var settings
  @Environment(\.dismiss) private var dismiss
  let location: CloudLocation
  @State private var folder: URL?
  @State private var direction = SyncPair.Direction.upload
  @State private var options = SyncOptions()
  @State private var schedule = SyncPair.Schedule.manual

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      Text("Keep a Folder in Step").font(.headline).accessibilityAddTraits(.isHeader).padding(14)
      Divider()
      Form {
        if let folders = store.serverFolders {
          // The server's own folder, which this Mac can't browse.
          LabeledContent("Folder on “\(folders.name)”") {
            Button(folder.map { $0.path } ?? String(localized: "Type…")) {
              let message = String(localized: "The folder that’s kept in step with the cloud.")
              if let path = ServerFolderPrompt.ask(folders, message: message, start: folder?.path) { folder = URL(filePath: path, directoryHint: .isDirectory) }
            }
          }
        } else {
          LabeledContent("Folder on This Mac") {
            Button(folder.map { FileManager.default.displayName(atPath: $0.path) } ?? String(localized: "Choose…")) {
              folder = FolderAccess.choose(startingAt: folder ?? settings.downloadFolder) ?? folder
            }
          }
        }
        LabeledContent("In the Cloud", value: cloud.title(of: location))
        Picker("Direction", selection: $direction) {
          ForEach(SyncPair.Direction.allCases) { Text($0.title).tag($0) }
        }
        Picker("Schedule", selection: $schedule) {
          ForEach(SyncPair.Schedule.allCases) { Text($0.title).tag($0) }
        }
        Section {
          Toggle("Replace files that changed", isOn: $options.replacesChanged)
          Toggle("Delete what’s deleted", isOn: $options.mirrorsDeletions)
          Toggle("Include hidden files", isOn: $options.includesHidden)
        } footer: {
          Text(SyncWords.optionsFooter(direction: direction, deletesToTrash: direction == .upload ? nil : CloudSync.hasTrash))
            .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
      }
      .formStyle(.grouped)
      .scrollContentBackground(.hidden)
      Divider()
      HStack {
        Text(
          store.remote == nil
            ? "Scheduled syncs run while Swirl is open, when the queue’s conditions let transfers go."
            : "Scheduled syncs run on the server, when its queue’s conditions let transfers go.")
          .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        Spacer()
        Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
        Button("Add") {
          if let folder { sync.add(folder: folder, cloud: location, direction: direction, options: options, schedule: schedule) }
          dismiss()
        }
        .keyboardShortcut(.defaultAction)
        .disabled(folder == nil)
      }
      .padding(14)
    }
    .frame(width: 520, height: 520)
  }
}

/// What a sync would do, before it does it.
private struct SyncPreviewSheet: View {
  @Environment(CloudSync.self) private var sync
  @Environment(CloudStore.self) private var cloud
  @Environment(\.dismiss) private var dismiss
  let id: UUID
  @State private var isConfirming = false

  var body: some View {
    let plan = sync.plans[id], pair = sync.pairs.first { $0.id == id }
    VStack(alignment: .leading, spacing: 0) {
      Text("What a Sync Would Do").font(.headline).accessibilityAddTraits(.isHeader).padding(14)
      Divider()
      Group {
        if let problem = sync.problems[id] {
          ContentUnavailableView("Couldn’t Look at Both Folders", systemImage: "exclamationmark.triangle", description: Text(problem))
        } else if let plan {
          List {
            SyncPlanSections(plan: plan, deletesToTrash: SyncWords.deletesToTrash(pair, cloud: cloud), totals: sync.totals[id])
          }
          .scrollContentBackground(.hidden)
        } else {
          ProgressView().accessibilityLabel(Text("Looking at both folders"))
        }
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity)
      Divider()
      HStack {
        if let plan { Text(sync.totals[id]?.words ?? SyncWords.total(plan)).font(.callout).foregroundStyle(.secondary) }
        Spacer()
        Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
        Button("Sync") {
          if let plan, !plan.replacements.isEmpty || !plan.deletions.isEmpty { isConfirming = true } else { start(confirmed: false) }
        }
        .keyboardShortcut(.defaultAction)
        .disabled(plan?.hasWork != true)
      }
      .padding(14)
    }
    .frame(width: 560, height: 480)
    .onAppear { sync.preview(id) }
    .confirmationDialog("Replace and Delete Files?", isPresented: $isConfirming) {
      Button("Replace and Delete", role: .destructive) { start(confirmed: true) }
      Button("Only Copy What’s New") { start(confirmed: false) }
      Button("Cancel", role: .cancel) {}
    } message: {
      if let plan { Text(SyncWords.confirmation(plan, deletesToTrash: SyncWords.deletesToTrash(pair, cloud: cloud))) }
    }
  }

  private func start(confirmed: Bool) {
    sync.run(id, confirmed: confirmed)
    dismiss()
  }
}

/// The plan by what happens, each with why.
struct SyncPlanSections: View {
  let plan: SyncPlan
  let deletesToTrash: Bool
  /// For a server's plan, of which only the first steps of each kind came.
  var totals: SyncPlanTotals? = nil

  var body: some View {
    section(String(localized: "Copied"), plan.copies, totals?.copies, systemImage: "plus.circle")
    section(String(localized: "Replaced"), plan.replacements, totals?.replacements, systemImage: "arrow.triangle.2.circlepath")
    section(deletesToTrash ? String(localized: "Moved to the Trash") : String(localized: "Deleted"), plan.deletions, totals?.deletions, systemImage: "trash")
    section(String(localized: "Left as They Are"), plan.left, totals?.left, systemImage: "hand.raised")
    let unchanged = totals?.unchanged ?? plan.unchanged
    if unchanged > 0 { Text("Already in step: \(unchanged)").foregroundStyle(.secondary) }
  }

  @ViewBuilder private func section(_ title: String, _ steps: [SyncStep], _ total: Int?, systemImage: String) -> some View {
    let count = max(total ?? steps.count, steps.count), shown = min(steps.count, 500)
    if count > 0 {
      Section {
        ForEach(steps.prefix(500)) { step in
          VStack(alignment: .leading, spacing: 2) {
            Text(step.path).lineLimit(1).truncationMode(.middle)
            Text(step.explanation).font(.caption).foregroundStyle(.secondary)
          }
          .accessibilityElement(children: .combine)
        }
        if count > shown { Text("And \(count - shown) more").foregroundStyle(.secondary) }
      } header: {
        Label { Text(verbatim: "\(title) (\(count))") } icon: { Image(systemName: systemImage) }
      }
    }
  }
}
