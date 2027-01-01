import CloudStorage
import SwiftUI
import UniformTypeIdentifiers

/// Folders on this device kept in step with folders of one connection, in one direction, and the preview of what a sync
/// would do. iOS only lets apps work for a short while after they leave the screen, so scheduled syncs run while Swirl
/// is open.
struct CloudSyncScreen: View {
  @Environment(CloudSync.self) private var sync
  @Environment(CloudStore.self) private var cloud
  @Environment(\.dismiss) private var dismiss
  let location: CloudLocation
  @State private var isAdding = false

  private var pairs: [SyncPair] { sync.pairs.filter { $0.cloud.account == location.account } }

  var body: some View {
    NavigationStack {
      List {
        if pairs.isEmpty {
          ContentUnavailableView(
            "No Folders Kept in Step", systemImage: "arrow.triangle.2.circlepath",
            description: Text("Copy what’s new in a folder on this device to the cloud, or the other way, by hand or on a schedule."))
            .listRowBackground(Color.clear)
        }
        ForEach(pairs) { pair in
          NavigationLink { SyncPairPage(id: pair.id) } label: { SyncPairLabel(pair: pair) }
        }
        Section {
          Button("Add Folder…", systemImage: "plus") { isAdding = true }
        } footer: {
          Text("Scheduled syncs run while Swirl is open, when the queue’s conditions let transfers go.")
        }
      }
      .canvasForm()
      .navigationTitle("Keep Folders in Step")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
      .sheet(isPresented: $isAdding) { AddSyncPage(location: location) }
    }
  }
}

private struct SyncPairLabel: View {
  @Environment(CloudSync.self) private var sync
  @Environment(CloudStore.self) private var cloud
  let pair: SyncPair

  var body: some View {
    VStack(alignment: .leading, spacing: 4) {
      Label {
        Text(pair.direction == .upload ? "\(pair.name) → \(cloud.title(of: pair.cloud))" : "\(cloud.title(of: pair.cloud)) → \(pair.name)")
          .lineLimit(2)
      } icon: {
        Image(systemName: pair.direction == .upload ? "arrow.up.circle" : "arrow.down.circle")
      }
      if let progress = sync.progress[pair.id] {
        ProgressView(value: progress.fraction).accessibilityValue(Text("\(progress.done) of \(progress.total)"))
      } else if let result = pair.lastResult {
        Text(result).font(.caption).foregroundStyle(pair.lastFailed ? .red : .secondary)
      } else {
        Text(pair.schedule.title).font(.caption).foregroundStyle(.secondary)
      }
    }
  }
}

/// One folder kept in step: its choices, its preview, and running it.
private struct SyncPairPage: View {
  @Environment(CloudSync.self) private var sync
  @Environment(CloudStore.self) private var cloud
  @Environment(\.dismiss) private var dismiss
  let id: UUID
  @State private var isConfirming = false

  var body: some View {
    if let pair = sync.pairs.first(where: { $0.id == id }) {
      let plan = sync.plans[id], deletesToTrash = SyncWords.deletesToTrash(pair, cloud: cloud)
      Form {
        Section {
          LabeledContent("Direction", value: pair.direction.title)
          Picker("Schedule", selection: Binding(get: { pair.schedule }, set: { sync.update(id, schedule: $0) })) {
            ForEach(SyncPair.Schedule.allCases) { Text($0.title).tag($0) }
          }
          Toggle("Replace files that changed", isOn: option(pair, \.replacesChanged))
          Toggle("Delete what’s deleted", isOn: option(pair, \.mirrorsDeletions))
          Toggle("Include hidden files", isOn: option(pair, \.includesHidden))
        } footer: {
          Text(SyncWords.optionsFooter(direction: pair.direction, deletesToTrash: pair.direction == .upload ? nil : CloudSync.hasTrash))
        }
        if let progress = sync.progress[id] {
          Section {
            ProgressView(value: progress.fraction) { Text(progress.current ?? "").lineLimit(1) }
              .accessibilityValue(Text("\(progress.done) of \(progress.total)"))
            Button("Stop", systemImage: "stop.circle", role: .destructive) { sync.cancel(id) }
          }
        } else {
          Section {
            if let problem = sync.problems[id] {
              Text(problem).foregroundStyle(.red)
            } else if let plan {
              Text(sync.totals[id]?.words ?? SyncWords.total(plan)).foregroundStyle(.secondary)
            } else if sync.planning.contains(id) {
              ProgressView().frame(maxWidth: .infinity)
            }
            Button("Look at What Would Happen", systemImage: "eye") { sync.preview(id) }.disabled(sync.planning.contains(id))
            Button("Sync Now", systemImage: "arrow.triangle.2.circlepath") {
              if let plan, !plan.replacements.isEmpty || !plan.deletions.isEmpty { isConfirming = true } else { sync.run(id, confirmed: false) }
            }
          } footer: {
            if let result = pair.lastResult { Text(result) }
          }
          if let plan { planSections(plan, deletesToTrash: deletesToTrash) }
        }
        Section {
          Button("Stop Keeping in Step", role: .destructive) {
            sync.remove(id)
            dismiss()
          }
        } footer: {
          Text("Nothing is deleted on either side.")
        }
      }
      .canvasForm()
      .navigationTitle(pair.name)
      .navigationBarTitleDisplayMode(.inline)
      .confirmationDialog("Replace and Delete Files?", isPresented: $isConfirming, titleVisibility: .visible) {
        Button("Replace and Delete", role: .destructive) { sync.run(id, confirmed: true) }
        Button("Only Copy What’s New") { sync.run(id, confirmed: false) }
        Button("Cancel", role: .cancel) {}
      } message: {
        if let plan { Text(SyncWords.confirmation(plan, deletesToTrash: deletesToTrash)) }
      }
    }
  }

  @ViewBuilder private func planSections(_ plan: SyncPlan, deletesToTrash: Bool) -> some View {
    // A server's plan only comes with the first steps of each kind, and how many there are.
    let totals = sync.totals[id]
    section(String(localized: "Copied"), plan.copies, totals?.copies)
    section(String(localized: "Replaced"), plan.replacements, totals?.replacements)
    section(deletesToTrash ? String(localized: "Moved to the Trash") : String(localized: "Deleted"), plan.deletions, totals?.deletions)
    section(String(localized: "Left as They Are"), plan.left, totals?.left)
    let unchanged = totals?.unchanged ?? plan.unchanged
    if unchanged > 0 { Section { Text("Already in step: \(unchanged)").foregroundStyle(.secondary) } }
  }

  @ViewBuilder private func section(_ title: String, _ steps: [SyncStep], _ total: Int?) -> some View {
    let count = max(total ?? steps.count, steps.count), shown = min(steps.count, 300)
    if count > 0 {
      Section {
        ForEach(steps.prefix(300)) { step in
          VStack(alignment: .leading, spacing: 2) {
            Text(step.path).lineLimit(2).truncationMode(.middle)
            Text(step.explanation).font(.caption).foregroundStyle(.secondary)
          }
          .accessibilityElement(children: .combine)
        }
        if count > shown { Text("And \(count - shown) more").foregroundStyle(.secondary) }
      } header: {
        // Text added to Text is deprecated from iOS 26 on.
        Text(verbatim: "\(title) (\(count))")
      }
    }
  }

  private func option(_ pair: SyncPair, _ key: WritableKeyPath<SyncOptions, Bool>) -> Binding<Bool> {
    Binding(get: { pair.options[keyPath: key] }) { value in
      var options = pair.options
      options[keyPath: key] = value
      sync.update(id, options: options)
    }
  }
}

/// A folder on this device, which way, what may happen, and when.
private struct AddSyncPage: View {
  @Environment(TorrentStore.self) private var store
  @Environment(CloudSync.self) private var sync
  @Environment(CloudStore.self) private var cloud
  @Environment(\.dismiss) private var dismiss
  let location: CloudLocation
  @State private var folder: URL?
  @State private var isPicking = false
  @State private var direction = SyncPair.Direction.upload
  @State private var options = SyncOptions()
  @State private var schedule = SyncPair.Schedule.manual

  var body: some View {
    NavigationStack {
      Form {
        Section {
          if let folders = store.serverFolders {
            // The server's own folder, which this device can't browse.
            Button { isPicking = true } label: {
              LabeledContent("Folder on “\(folders.name)”", value: folder?.path ?? String(localized: "Type…"))
            }
          } else {
            Button { isPicking = true } label: {
              LabeledContent("Folder on This Device", value: folder?.lastPathComponent ?? String(localized: "Choose…"))
            }
          }
          LabeledContent("In the Cloud", value: cloud.title(of: location))
          Picker("Direction", selection: $direction) {
            ForEach(SyncPair.Direction.allCases) { Text($0.title).tag($0) }
          }
          Picker("Schedule", selection: $schedule) {
            ForEach(SyncPair.Schedule.allCases) { Text($0.title).tag($0) }
          }
        }
        Section {
          Toggle("Replace files that changed", isOn: $options.replacesChanged)
          Toggle("Delete what’s deleted", isOn: $options.mirrorsDeletions)
          Toggle("Include hidden files", isOn: $options.includesHidden)
        } footer: {
          Text(SyncWords.optionsFooter(direction: direction, deletesToTrash: direction == .upload ? nil : CloudSync.hasTrash))
        }
      }
      .canvasForm()
      .navigationTitle("Keep a Folder in Step")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
        ToolbarItem(placement: .confirmationAction) {
          Button("Add") {
            if let folder { sync.add(folder: folder, cloud: location, direction: direction, options: options, schedule: schedule) }
            dismiss()
          }
          .disabled(folder == nil)
        }
      }
      .fileImporter(isPresented: Binding(get: { isPicking && store.serverFolders == nil }, set: { isPicking = $0 }), allowedContentTypes: [.folder]) { result in
        guard case .success(let url) = result else { return }
        // Kept open, so that its access can be saved and the folder read later.
        _ = url.startAccessingSecurityScopedResource()
        folder = url
      }
      .serverFolderPrompt(
        isPresented: Binding(get: { isPicking && store.serverFolders != nil }, set: { isPicking = $0 }), folders: store.serverFolders, start: folder?.path
      ) { folder = URL(filePath: $0, directoryHint: .isDirectory) }
    }
  }
}
