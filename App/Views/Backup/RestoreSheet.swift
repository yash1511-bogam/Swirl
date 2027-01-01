import AppKit
import CloudStorage
import SwiftUI
import TorrentEngine

/// What a backup has, checked from its start to its end, and what of it comes back where. Nothing changes before
/// Restore.
struct RestoreSheet: View {
  @Environment(BackupStore.self) private var backups
  @Environment(CloudStore.self) private var cloud
  @Environment(AppSettings.self) private var settings
  @Environment(\.dismiss) private var dismiss
  let preview: BackupPreview
  @State private var choices = RestoreChoices()
  /// The backup's folders, and where they are on this Mac.
  @State private var folders: [String: String] = [:]
  /// The backup's connections that aren't here, and which of this Mac's they are: "" saves on this Mac instead.
  @State private var accounts: [String: String] = [:]
  @State private var chosen: Set<TorrentID> = []
  @State private var summary: RestoreSummary?
  @State private var problem: String?
  @State private var isLoaded = false
  @State private var confirmsReplacing = false

  private var hasSecrets: Bool { !preview.connections.isEmpty || preview.hasFeedLogins || preview.hasProxyPassword }
  private var isEmptyChoice: Bool {
    !(choices.transfers && !chosen.isEmpty) && !(choices.settings && preview.hasSettings) && !(choices.feeds && preview.feedCount > 0)
      && !(choices.connections && hasSecrets)
  }

  /// What the restore puts in place of what's on this Mac, in words, so that it's asked first.
  private var replacements: [String] {
    var lines: [String] = []
    if choices.settings, preview.hasSettings {
      lines.append(String(localized: "The backup’s settings, with the categories and their rules, take the place of this Mac’s the next time Swirl opens."))
    }
    if choices.feeds, preview.feedCount > 0 || preview.ruleCount > 0 {
      lines.append(
        String(localized: "The backup’s feeds and their rules take the place of this Mac’s the next time Swirl opens. A copy of this Mac’s stays beside them."))
    }
    if choices.transfers, choices.replacesExisting, !chosen.isEmpty { lines.append(String(localized: "Transfers that are here already take the backup’s state.")) }
    return lines
  }

  var body: some View {
    VStack(spacing: 0) {
      if let summary {
        RestoreSummaryView(summary: summary)
      } else {
        Form {
          aboutSection
          if choices.transfers, !preview.folders.isEmpty { foldersSection }
          if choices.transfers || choices.settings, !preview.accounts.isEmpty { accountsSection }
          if choices.transfers, !preview.transfers.isEmpty { transfersSection }
          if let work = backups.work, work.kind == .restore { Section { BackupWorkRow(work: work) } }
          if let problem { Section { ProblemLabel(text: problem) } }
        }
        .formStyle(.grouped)
      }
      Divider()
      HStack {
        if summary?.needsRestart == true {
          Button("Quit Swirl") { NSApp.terminate(nil) }
        }
        Spacer()
        if summary == nil {
          Button("Cancel", role: .cancel) {
            if backups.work?.kind == .restore { backups.cancel() }
            dismiss()
          }
          .keyboardShortcut(.cancelAction)
          Button("Restore") { if replacements.isEmpty { restore() } else { confirmsReplacing = true } }
            .keyboardShortcut(.defaultAction)
            .disabled(isEmptyChoice || backups.work != nil)
        } else {
          Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
        }
      }
      .padding()
    }
    .frame(minWidth: 560, idealWidth: 600, minHeight: 520, idealHeight: 680)
    .confirmationDialog("Replace What’s on This Mac?", isPresented: $confirmsReplacing) {
      Button("Restore and Replace", role: .destructive) { restore() }
      Button("Cancel", role: .cancel) {}
    } message: {
      Text(replacements.joined(separator: " "))
    }
    .onAppear(perform: load)
  }

  // MARK: Sections

  private var aboutSection: some View {
    Section {
      LabeledContent("Made", value: preview.about.created.formatted(date: .abbreviated, time: .shortened))
      LabeledContent("On", value: [preview.about.system, preview.about.appVersion.map { String(localized: "Swirl \($0)") }].compactMap { $0 }.joined(separator: ", "))
      LabeledContent("Encrypted", value: preview.about.isEncrypted ? String(localized: "Yes") : String(localized: "No"))
      Toggle(isOn: $choices.transfers) {
        Text("Transfers")
        Text("Transfers: \(preview.transfers.count)")
      }
      .disabled(preview.transfers.isEmpty)
      Toggle(isOn: $choices.settings) {
        Text("Settings")
        Text("With the categories and their rules: \(preview.categoryCount)")
      }
      .disabled(!preview.hasSettings)
      Toggle(isOn: $choices.feeds) {
        Text("Feeds")
        Text("Feeds: \(preview.feedCount) · Rules: \(preview.ruleCount)")
      }
      .disabled(preview.feedCount == 0 && preview.ruleCount == 0)
      if hasSecrets {
        Toggle(isOn: $choices.connections) {
          Text("Cloud connections and passwords")
          Text(secretsSummary)
        }
      }
    } header: {
      Text("What’s in It")
    } footer: {
      Text(
        preview.about.isEncrypted
          ? "Settings and feeds come back when Swirl opens again. Transfers and connections come back at once."
          : "Settings and feeds come back when Swirl opens again. Transfers come back at once. A backup without a password has no cloud connections or passwords."
      )
      .foregroundStyle(.secondary)
    }
  }

  private var secretsSummary: String {
    var parts: [String] = []
    if !preview.connections.isEmpty { parts.append(String(localized: "Connections: \(preview.connections.count)")) }
    if preview.hasFeedLogins { parts.append(String(localized: "Logins of feeds")) }
    if preview.hasProxyPassword { parts.append(String(localized: "The proxy’s password")) }
    return parts.joined(separator: " · ")
  }

  private var foldersSection: some View {
    Section {
      ForEach(preview.folders, id: \.self) { from in
        FolderMappingRow(from: from, to: Binding(get: { folders[from] }, set: { folders[from] = $0 }))
      }
      LabeledContent("For the rest") {
        Button(FileManager.default.displayName(atPath: (choices.fallbackFolder ?? settings.downloadFolder).path)) {
          if let url = FolderAccess.choose(startingAt: choices.fallbackFolder ?? settings.downloadFolder) { choices.fallbackFolder = url }
        }
        .help((choices.fallbackFolder ?? settings.downloadFolder).path)
      }
    } header: {
      Text("Folders")
    } footer: {
      Text("Where the folders of the device that made the backup are on this Mac. Files that are found there keep their progress; the others start again once you resume them.")
        .foregroundStyle(.secondary)
    }
  }

  private var accountsSection: some View {
    Section {
      ForEach(preview.accounts) { account in
        LabeledContent {
          if account.isHere {
            Text("On this Mac").foregroundStyle(.secondary)
          } else if account.comesAlong, choices.connections {
            Text("Comes with the backup").foregroundStyle(.secondary)
          } else {
            Picker(account.name ?? String(localized: "A cloud connection"), selection: Binding(get: { accounts[account.id] }, set: { accounts[account.id] = $0 })) {
              Text("Wait for It").tag(String?.none)
              Text("Save on This Mac Instead").tag(String?.some(""))
              if !cloud.places.isEmpty { Divider() }
              ForEach(cloud.places) { here in Text(here.name).tag(String?.some(here.id.uuidString)) }
            }
            .labelsHidden()
            .fixedSize()
          }
        } label: {
          Label {
            Text(account.name ?? String(localized: "A cloud connection"))
          } icon: {
            if let provider = account.provider { provider.logo } else { Image(systemName: "externaldrive.badge.icloud") }
          }
        }
      }
    } header: {
      Text("Cloud Connections")
    } footer: {
      Text("Transfers that go to a connection that isn’t here wait for it, unless you choose another one or this Mac.")
        .foregroundStyle(.secondary)
    }
  }

  private var transfersSection: some View {
    Section {
      Toggle("Replace transfers that are here already", isOn: $choices.replacesExisting)
      Picker("Check their files", selection: $choices.check) {
        Text("Quickly").tag(ImportCheck.quick)
        Text("Every Piece").tag(ImportCheck.full)
      }
      List {
        ForEach(preview.transfers) { transfer in
          Toggle(isOn: Binding(get: { chosen.contains(transfer.id) }, set: { if $0 { chosen.insert(transfer.id) } else { chosen.remove(transfer.id) } })) {
            HStack {
              Text(transfer.name).lineLimit(1).truncationMode(.middle)
              Spacer()
              Text(transfer.size > 0 ? "\(Format.bytes(transfer.size)) · \(Format.percent(transfer.progress))" : Format.percent(transfer.progress))
                .font(.caption)
                .monospacedDigit()
                .foregroundStyle(.secondary)
            }
          }
          .toggleStyle(.checkbox)
        }
      }
      .frame(minHeight: 140, maxHeight: 240)
    } header: {
      HStack {
        Text("Transfers")
        Spacer()
        Button("Select All") { chosen = Set(preview.transfers.map(\.id)) }
        Button("Select None") { chosen = [] }
      }
      .buttonStyle(.borderless)
    } footer: {
      Text(
        choices.check == .quick
          ? "A quick check reads a few pieces of each, and checks in full what doesn’t fit."
          : "Every piece is read and checked, which takes as long as reading all of it."
      )
      .foregroundStyle(.secondary)
    }
  }

  // MARK: Doing it

  private func load() {
    guard !isLoaded else { return }
    isLoaded = true
    for mapping in preview.suggestions { folders[mapping.from] = mapping.to }
    chosen = Set(preview.transfers.map(\.id))
    choices.transfers = !preview.transfers.isEmpty
    choices.settings = preview.hasSettings
    choices.feeds = preview.feedCount > 0 || preview.ruleCount > 0
    choices.connections = hasSecrets
  }

  private func restore() {
    var choices = choices
    choices.folders = folders.map { FolderMapping(from: $0.key, to: $0.value) }
    choices.accounts = accounts
    choices.only = chosen.count == preview.transfers.count ? nil : chosen
    problem = nil
    Task {
      do {
        summary = try await backups.restore(preview, choices: choices)
      } catch {
        if error is CancellationError || (error as? BackupError) == .cancelled { return }
        problem = error.localizedDescription
      }
    }
  }
}

/// A folder of another device or app, and where it is on this Mac.
struct FolderMappingRow: View {
  let from: String
  @Binding var to: String?

  var body: some View {
    LabeledContent {
      Menu(to.map { FileManager.default.displayName(atPath: $0) } ?? String(localized: "Not on This Mac")) {
        Button("Choose Folder…", systemImage: "folder") {
          let start = to.map { URL(filePath: $0, directoryHint: .isDirectory) } ?? FolderAccess.defaultDownloadsFolder
          if let url = FolderAccess.choose(startingAt: start, message: String(localized: "Choose where “\(from)” is on this Mac.")) { to = url.path }
        }
        Button("Not on This Mac") { to = nil }
      }
      .fixedSize()
      .help(to ?? "")
    } label: {
      Text(from).font(.callout.monospaced()).lineLimit(1).truncationMode(.middle).help(from)
    }
  }
}

/// What a restore brought back.
private struct RestoreSummaryView: View {
  let summary: RestoreSummary

  var body: some View {
    Form {
      Section {
        if let report = summary.transfers { ReportRows(report: report) }
        if summary.connections > 0 { LabeledContent("Cloud connections", value: summary.connections.formatted()) }
        if summary.webDownloads > 0 { LabeledContent("Web downloads", value: summary.webDownloads.formatted()) }
      } header: {
        Text("Restored")
      } footer: {
        if summary.needsRestart {
          Text("Settings and feeds come back when Swirl opens again. Quit Swirl now, or they come back the next time.").foregroundStyle(.secondary)
        }
      }
      if let problems = summary.transfers?.problems, !problems.isEmpty {
        Section("Problems") {
          ForEach(problems.prefix(50), id: \.self) { Text($0).font(.callout).foregroundStyle(.secondary) }
        }
      }
    }
    .formStyle(.grouped)
  }
}

/// The numbers of a restore, an import or a repair.
struct ReportRows: View {
  let report: RestoreReport

  var body: some View {
    LabeledContent("Added", value: report.added.formatted())
    if report.replaced > 0 { LabeledContent("Replaced", value: report.replaced.formatted()) }
    if report.alreadyHere > 0 { LabeledContent("There already", value: report.alreadyHere.formatted()) }
    if report.checking > 0 { LabeledContent("Being checked in full", value: report.checking.formatted()) }
    if report.withoutFiles > 0 { LabeledContent("Files not found", value: report.withoutFiles.formatted()) }
  }
}
