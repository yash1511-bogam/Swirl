import CloudStorage
import SwiftUI
import TorrentEngine

/// Bringing a backup back, after it was read and checked whole: what's in it, what of it comes back, where the other
/// device's folders and cloud connections are here, and how carefully the files that are found are checked.
struct RestoreSheet: View {
  @Environment(BackupStore.self) private var backups
  @Environment(AppModel.self) private var app
  @Environment(\.dismiss) private var dismiss
  let preview: BackupPreview
  @State private var choices = RestoreChoices()
  @State private var folders: [FolderMapping] = []
  @State private var fallback: String?
  /// The backup's connections by their IDs, and the ones they are here; "" saves on this device instead.
  @State private var accounts: [String: String] = [:]
  @State private var chosen: Set<TorrentID> = []
  @State private var summary: RestoreSummary?
  @State private var problem: String?

  private var isWorking: Bool { backups.work?.kind == .restore }
  /// This device's connections, also while a paired server is shown: a backup always comes back here.
  private var cloud: CloudStore { app.cloud }
  private var hasSecrets: Bool { !preview.connections.isEmpty || preview.hasFeedLogins || preview.hasProxyPassword }
  /// Connections the backup names that this device doesn't have.
  private var missing: [BackupPreview.Account] { preview.accounts.filter { !$0.isHere } }

  var body: some View {
    NavigationStack {
      Form {
        Group {
          about
          if let summary {
            result(summary)
          } else {
            contents
            if choices.transfers, !preview.transfers.isEmpty { transfers }
            if choices.transfers || choices.settings, !folders.isEmpty { FolderMappingSection(mappings: $folders, fallback: $fallback) }
            if !missing.isEmpty { connections }
          }
          if let problem { Section { NoticeLabel(text: problem) } }
        }
        .listRowBackground(Color.cardFill)
        .disabled(isWorking)
      }
      .canvasForm()
      .navigationTitle("Restore")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          if summary == nil {
            Button("Cancel", systemImage: "xmark") {
              if isWorking { backups.cancel() }
              dismiss()
            }
          } else {
            Button("Done", systemImage: "checkmark") { dismiss() }
          }
        }
      }
      .barsOnTop()
      .safeAreaInset(edge: .bottom) {
        if isWorking {
          BackupWorkCard()
        } else if summary == nil {
          BigButton(title: "Restore", symbol: "clock.arrow.circlepath", action: restore).disabled(!canRestore)
        }
      }
    }
    .interactiveDismissDisabled(isWorking)
    .whenOpened {
      folders = preview.suggestions
      chosen = Set(preview.transfers.map(\.id))
      choices.settings = preview.hasSettings
      choices.feeds = preview.feedCount > 0 || preview.ruleCount > 0
      choices.connections = hasSecrets
      // A connection that comes along keeps its transfers. The others wait for theirs until they're chosen.
      for account in missing where account.comesAlong { accounts[account.id] = account.id }
    }
  }

  private var canRestore: Bool {
    (choices.transfers && !chosen.isEmpty) || (choices.settings && preview.hasSettings) || (choices.feeds && (preview.feedCount > 0 || preview.ruleCount > 0))
      || (choices.connections && hasSecrets)
  }

  private var about: some View {
    Section {
      LabeledContent("Created", value: preview.about.created.formatted(date: .abbreviated, time: .shortened))
      LabeledContent("System", value: preview.about.system)
      if let version = preview.about.appVersion { LabeledContent("Swirl", value: version) }
      if preview.about.isEncrypted { Label("Encrypted with its password", systemImage: "lock.fill") }
    } header: {
      Text("The Backup")
    }
  }

  private var contents: some View {
    Section {
      if !preview.transfers.isEmpty {
        choice("Transfers", String(localized: "Transfers: \(preview.transfers.count)"), $choices.transfers)
      }
      if preview.hasSettings {
        choice("Settings and Categories", String(localized: "Categories: \(preview.categoryCount)"), $choices.settings)
      }
      if preview.feedCount > 0 || preview.ruleCount > 0 {
        choice("Feeds and Their Rules", String(localized: "Feeds: \(preview.feedCount) · Rules: \(preview.ruleCount)"), $choices.feeds)
      }
      if hasSecrets {
        choice("Cloud Connections and Logins", String(localized: "Connections: \(preview.connections.count)"), $choices.connections)
      }
    } header: {
      Text("Bring Back")
    } footer: {
      Text("Transfers and connections come back at once. Settings and feeds replace the ones here the next time Swirl starts, and the ones they replace are kept beside them.")
    }
  }

  private func choice(_ title: LocalizedStringKey, _ detail: String, _ isOn: Binding<Bool>) -> some View {
    Toggle(isOn: isOn) {
      VStack(alignment: .leading, spacing: 2) {
        Text(title)
        Text(verbatim: detail).font(.footnote).foregroundStyle(.secondary)
      }
    }
  }

  private var transfers: some View {
    Section {
      NavigationLink {
        TransferChoices(transfers: preview.transfers, chosen: $chosen)
      } label: {
        LabeledContent("Choose Transfers", value: String(localized: "\(chosen.count) of \(preview.transfers.count)"))
      }
      Toggle("Replace transfers that are here", isOn: $choices.replacesExisting)
      Picker("Check Their Files", selection: $choices.check) {
        Text("Quick").tag(ImportCheck.quick)
        Text("Every Piece").tag(ImportCheck.full)
      }
    } footer: {
      Text(
        choices.check == .quick
          ? "Quick looks at the files’ sizes and a few pieces, and checks every piece of what doesn’t fit."
          : "Every piece is read and checked, which takes as long as reading all of it.")
    }
  }

  private var connections: some View {
    Section {
      ForEach(missing) { account in
        Picker(selection: Binding { accounts[account.id] } set: { accounts[account.id] = $0 }) {
          if account.comesAlong, choices.connections { Text("The One in the Backup").tag(String?.some(account.id)) }
          ForEach(cloud.accounts) { Text($0.name).tag(String?.some($0.id.uuidString)) }
          Text("Save on This Device").tag(String?.some(""))
          Text("Wait for It").tag(String?.none)
        } label: {
          Label {
            Text(account.name ?? String(localized: "Removed Connection"))
          } icon: {
            if let provider = account.provider { CloudIcon(provider: provider, size: 20) } else { Image(systemName: "externaldrive.badge.icloud") }
          }
        }
      }
    } header: {
      Text("Cloud Connections")
    } footer: {
      Text("Transfers and categories that went to these connections go to the one you choose. Those that wait go on once the connection is here.")
    }
  }

  private func result(_ summary: RestoreSummary) -> some View {
    Group {
      Section {
        if let report = summary.transfers { ReportRows(report: report) }
        if summary.connections > 0 { LabeledContent("Cloud connections", value: summary.connections.formatted()) }
        if summary.webDownloads > 0 { LabeledContent("Web downloads", value: summary.webDownloads.formatted()) }
      } header: {
        Text("Restored")
      } footer: {
        if (summary.transfers?.withoutFiles ?? 0) > 0 { Text("Transfers whose files weren’t found start again once you resume them.") }
      }
      if summary.needsRestart {
        Section {
          Label(
            "Settings and feeds from the backup are put in place the next time Swirl starts. To do it now, close Swirl in the app switcher and open it again.",
            systemImage: "arrow.clockwise.circle")
        }
      }
      ProblemList(problems: summary.transfers?.problems ?? [])
    }
  }

  private func restore() {
    var choices = self.choices
    choices.folders = folders
    choices.fallbackFolder = fallback.map { URL(filePath: $0, directoryHint: .isDirectory) }
    choices.accounts = accounts.filter { key, value in value == "" || cloud.account(UUID(uuidString: value)) != nil || value == key }
    choices.only = chosen.count == preview.transfers.count ? nil : chosen
    problem = nil
    Task {
      do {
        let done = try await backups.restore(preview, choices: choices)
        Motion.run { summary = done }
        Haptics.play(.success)
      } catch is CancellationError {
      } catch {
        if case BackupError.cancelled? = error as? BackupError { return }
        problem = error.localizedDescription
        Haptics.play(.failure)
      }
    }
  }
}

/// What a restore or a move brought in.
private struct ReportRows: View {
  let report: RestoreReport

  var body: some View {
    LabeledContent("Added", value: report.added.formatted())
    if report.replaced > 0 { LabeledContent("Replaced", value: report.replaced.formatted()) }
    if report.alreadyHere > 0 { LabeledContent("Already here", value: report.alreadyHere.formatted()) }
    if report.checking > 0 { LabeledContent("Being checked", value: report.checking.formatted()) }
    if report.withoutFiles > 0 { LabeledContent("Without their files", value: report.withoutFiles.formatted()) }
  }
}

/// The transfers of a backup to bring back, each by its name, with a search.
private struct TransferChoices: View {
  let transfers: [BackupTransferSummary]
  @Binding var chosen: Set<TorrentID>
  @State private var search = ""

  private var shown: [BackupTransferSummary] {
    let query = search.trimmingCharacters(in: .whitespaces)
    return query.isEmpty ? transfers : transfers.filter { $0.name.localizedStandardContains(query) }
  }

  var body: some View {
    let all = Set(transfers.map(\.id))
    List(shown) { transfer in
      let isChosen = chosen.contains(transfer.id)
      Button {
        Haptics.play(.tick)
        chosen.formSymmetricDifference([transfer.id])
      } label: {
        HStack(spacing: 12) {
          Image(systemName: isChosen ? "checkmark.circle.fill" : "circle")
            .font(.system(size: 22, weight: .medium))
            .foregroundStyle(isChosen ? AnyShapeStyle(.tint) : AnyShapeStyle(.tertiary))
            .accessibilityHidden(true)
          VStack(alignment: .leading, spacing: 2) {
            Text(transfer.name).foregroundStyle(Color.primary).lineLimit(2)
            Text(details(transfer)).font(.caption).monospacedDigit().foregroundStyle(.secondary)
          }
        }
        .contentShape(.rect)
      }
      .accessibilityAddTraits(isChosen ? .isSelected : [])
      .listRowBackground(Color.cardFill)
    }
    .canvasForm()
    .searchable(text: $search, prompt: "Search Transfers")
    .navigationTitle("Transfers")
    .navigationBarTitleDisplayMode(.inline)
    .toolbar {
      ToolbarItem(placement: .topBarTrailing) {
        Button(chosen == all ? "Select None" : "Select All") {
          Haptics.play(.tick)
          chosen = chosen == all ? [] : all
        }
      }
    }
  }

  private func details(_ transfer: BackupTransferSummary) -> String {
    var parts: [String] = []
    if transfer.size > 0 { parts.append(Format.bytes(transfer.size)) }
    parts.append(Format.percent(transfer.progress))
    return parts.joined(separator: " · ")
  }
}

/// Moving in from another app: what was read of its list, where its folders are here, what becomes of its categories,
/// and every transfer with whether it's new and whether its files were found, before anything is added.
struct MoveInSheet: View {
  @Environment(BackupStore.self) private var backups
  @Environment(TorrentStore.self) private var store
  @Environment(\.dismiss) private var dismiss
  let scan: ImportScan
  @State private var folders: [FolderMapping] = []
  @State private var fallback: String?
  /// What each of the other app's categories becomes here.
  @State private var categories: [String: CategoryFate] = [:]
  @State private var keepsStates = false
  @State private var check: ImportCheck = .quick
  @State private var chosen: Set<TorrentID> = []
  @State private var items: [ImportPreviewItem]?
  @State private var report: RestoreReport?
  @State private var problem: String?

  enum CategoryFate: Hashable {
    case label
    case new
    case category(String)
  }

  private struct Choices: Equatable {
    var folders: [FolderMapping]
    var fallback: String?
    var categories: [String: CategoryFate]
    var keepsStates: Bool
    var check: ImportCheck
  }

  private var isWorking: Bool { backups.work?.kind == .importing }

  var body: some View {
    NavigationStack {
      Form {
        Group {
          Section {
            LabeledContent(scan.client.name, value: FilesApp.name(of: scan.folder))
            LabeledContent("Transfers", value: scan.transfers.count.formatted())
            if !scan.problems.isEmpty {
              DisclosureGroup(String(localized: "Files that couldn’t be read: \(scan.problems.count)")) {
                ForEach(Array(scan.problems.prefix(50).enumerated()), id: \.offset) { Text(verbatim: $0.element).font(.footnote) }
              }
            }
          } footer: {
            Text("Nothing of the other app’s changes. Close it before its transfers run here: two apps must never write the same files.")
          }
          if let report {
            Section {
              ReportRows(report: report)
            } header: {
              Text("Moved In")
            } footer: {
              if report.withoutFiles > 0 { Text("Transfers whose files weren’t found start again once you resume them.") }
            }
            ProblemList(problems: report.problems)
          } else {
            if !scan.categories.isEmpty { categoryChoices }
            if !folders.isEmpty { FolderMappingSection(mappings: $folders, fallback: $fallback) }
            startChoices
            list
          }
          if let problem { Section { NoticeLabel(text: problem) } }
        }
        .listRowBackground(Color.cardFill)
        .disabled(isWorking)
      }
      .canvasForm()
      .navigationTitle(String(localized: "From \(scan.client.name)"))
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          if report == nil {
            Button("Cancel", systemImage: "xmark") {
              if isWorking { backups.cancel() }
              dismiss()
            }
          } else {
            Button("Done", systemImage: "checkmark") { dismiss() }
          }
        }
      }
      .barsOnTop()
      .safeAreaInset(edge: .bottom) {
        if isWorking {
          BackupWorkCard()
        } else if report == nil {
          BigButton(title: "Move In", detail: String(localized: "Transfers: \(chosen.count)"), symbol: "square.and.arrow.down", action: moveIn)
            .disabled(chosen.isEmpty || backups.work != nil)
        }
      }
    }
    .interactiveDismissDisabled(isWorking)
    .whenOpened {
      folders = backups.suggestedFolders(for: scan)
      chosen = Set(scan.transfers.map(\.id))
      for (name, _) in scan.categories {
        categories[name] = store.categories.category(named: name).map { .category($0.id) } ?? .label
      }
    }
    .task(id: Choices(folders: folders, fallback: fallback, categories: categories, keepsStates: keepsStates, check: check)) { await refresh() }
  }

  private var categoryChoices: some View {
    Section {
      ForEach(scan.categories, id: \.name) { category in
        let same = store.categories.category(named: category.name)
        Picker(selection: Binding { categories[category.name] ?? .label } set: { categories[category.name] = $0 }) {
          // A category of the same name here is always the one it goes into.
          if same == nil {
            Text("A Label").tag(CategoryFate.label)
            Text("New Category").tag(CategoryFate.new)
          }
          ForEach(store.categories.categories) { Text($0.name).tag(CategoryFate.category($0.id)) }
        } label: {
          VStack(alignment: .leading, spacing: 2) {
            Text(verbatim: category.name)
            Text("\(category.count) transfers").font(.footnote).foregroundStyle(.secondary)
          }
        }
      }
    } header: {
      Text("Its Categories")
    } footer: {
      Text("Each becomes a label, a new Swirl category, or goes into one you have.")
    }
  }

  private var startChoices: some View {
    Section {
      Toggle("Run them as they ran there", isOn: $keepsStates)
      Picker("Check Their Files", selection: $check) {
        Text("Quick").tag(ImportCheck.quick)
        Text("Every Piece").tag(ImportCheck.full)
      }
    } footer: {
      Text(
        keepsStates
          ? "Transfers run, wait and stay paused as they did in the other app."
          : "Everything comes in paused, so that you can close the other app first.")
    }
  }

  private var list: some View {
    Section {
      if let items {
        ForEach(items) { item in
          let isChosen = chosen.contains(item.id)
          Button {
            Haptics.play(.tick)
            chosen.formSymmetricDifference([item.id])
          } label: {
            HStack(alignment: .top, spacing: 12) {
              Image(systemName: isChosen ? "checkmark.circle.fill" : "circle")
                .font(.system(size: 22, weight: .medium))
                .foregroundStyle(isChosen ? AnyShapeStyle(.tint) : AnyShapeStyle(.tertiary))
                .accessibilityHidden(true)
              VStack(alignment: .leading, spacing: 2) {
                Text(item.name).foregroundStyle(Color.primary).lineLimit(2)
                Text(details(item)).font(.caption).monospacedDigit().foregroundStyle(.secondary)
                if item.isAlreadyHere {
                  Text("Already in Swirl").font(.caption).foregroundStyle(.secondary)
                } else if !item.filesFound, item.progress > 0 {
                  Text("Its files weren’t found, so it starts again.").font(.caption).foregroundStyle(.orange)
                }
                ForEach(Array(item.notes.prefix(3).enumerated()), id: \.offset) { Text(verbatim: $0.element).font(.caption).foregroundStyle(.secondary) }
              }
            }
            .contentShape(.rect)
          }
          .accessibilityAddTraits(isChosen ? .isSelected : [])
        }
      } else {
        ProgressView().frame(maxWidth: .infinity)
      }
    } header: {
      HStack {
        Text("Transfers")
        Spacer()
        let all = Set(scan.transfers.map(\.id))
        Button(chosen == all ? "Select None" : "Select All") {
          Haptics.play(.tick)
          chosen = chosen == all ? [] : all
        }
        .textCase(nil)
      }
    }
  }

  private func details(_ item: ImportPreviewItem) -> String {
    var parts: [String] = []
    if item.size > 0 { parts.append(Format.bytes(item.size)) }
    parts.append(Format.percent(item.progress))
    parts.append(FilesApp.name(of: URL(filePath: item.folder, directoryHint: .isDirectory)))
    if let category = store.categories.category(item.category) { parts.append(category.name) }
    return parts.joined(separator: " · ")
  }

  /// How the transfers come in. Categories to be made are only made once they really come.
  private func importOptions(making: Bool) -> ImportOptions {
    var options = ImportOptions()
    options.folders = folders
    options.fallbackFolder = fallback
    options.keepsStates = keepsStates
    options.check = check
    options.only = chosen.count == scan.transfers.count ? nil : chosen
    options.categoriesBecomeLabels = true
    var map: [String: String] = [:]
    for (name, fate) in categories { if case .category(let id) = fate { map[name] = id } }
    let new = categories.filter { $0.value == .new }.map(\.key)
    if making, !new.isEmpty { map.merge(backups.makeCategories(new)) { _, made in made } }
    options.categories = map
    return options
  }

  private func refresh() async {
    try? await Task.sleep(for: .milliseconds(200))
    guard !Task.isCancelled else { return }
    var options = importOptions(making: false)
    // Every transfer stays in the list, so that one that was left out can be chosen again.
    options.only = nil
    let found = await backups.preview(scan, options: options)
    guard !Task.isCancelled else { return }
    items = found
  }

  private func moveIn() {
    let chosenOptions = importOptions(making: true)
    problem = nil
    Task {
      do {
        let done = try await backups.importTransfers(scan, options: chosenOptions)
        Motion.run { report = done }
        Haptics.play(.success)
      } catch is CancellationError {
      } catch {
        if case BackupError.cancelled? = error as? BackupError { return }
        problem = error.localizedDescription
        Haptics.play(.failure)
      }
    }
  }
}
