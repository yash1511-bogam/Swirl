import CloudStorage
import SwiftUI
import TorrentEngine
import UniformTypeIdentifiers

/// Settings › Backup & Moving: everything in one file, automatic copies, bringing a backup back, moving in from another
/// app, moving out, and repairing a damaged library. Files come from and go to the Files app; what's under way shows at the
/// top, with a way to stop it.
struct BackupPage: View {
  @Environment(BackupStore.self) private var backups
  @State private var isBackingUp = false
  @State private var picksBackup = false
  @State private var preview: BackupPreview?
  /// A backup that asks for its password, and whether the last one was wrong.
  @State private var locked: URL?
  @State private var password = ""
  @State private var wasWrong = false
  @State private var client: TorrentClient = .qBittorrent
  @State private var picksClientFolder = false
  @State private var scanned: ScannedList?
  @State private var picksExportFolder = false
  @State private var exported: ExportReport?
  @State private var isRepairing = false
  @State private var isHealthy: Bool?
  @State private var problem: Problem?

  struct Problem: Identifiable {
    let id = UUID()
    var title: String
    var message: String
  }

  /// Another app's list, read and ready to be looked at.
  struct ScannedList: Identifiable {
    let id = UUID()
    let scan: ImportScan
  }

  var body: some View {
    SettingsForm {
      if backups.waitsForRestart {
        Section {
          Label(
            "Settings and feeds from the backup are put in place the next time Swirl starts. To do it now, close Swirl in the app switcher and open it again.",
            systemImage: "arrow.clockwise.circle")
        }
      }
      if let work = backups.work { Section { BackupWorkRow(work: work) } }
      Section {
        Button("Back Up Now…", systemImage: "externaldrive.badge.plus") { isBackingUp = true }
        Button("Restore a Backup…", systemImage: "clock.arrow.circlepath") { picksBackup = true }
          .fileImporter(isPresented: $picksBackup, allowedContentTypes: [.item]) { result in
            if case .success(let url) = result { open(url, password: nil) }
          }
      } footer: {
        Text("A backup keeps your transfers with how far they got, your settings, categories and feeds in one file. With a password of its own, it also keeps your cloud connections and logins.")
      }
      .disabled(backups.work != nil)
      AutomaticBackupsSection { open($0, password: nil) }
      moving
      repair
    }
    .sheet(isPresented: $isBackingUp) { BackUpSheet() }
    .sheet(item: $preview) { RestoreSheet(preview: $0) }
    .sheet(item: $scanned) { MoveInSheet(scan: $0.scan) }
    .sheet(isPresented: $isRepairing, onDismiss: checkHealth) { RepairSheet() }
    .alert("Password", isPresented: Binding { locked != nil } set: { if !$0 { locked = nil } }) {
      SecureField("Password", text: $password)
      Button("Open") { [locked] in
        // Kept only while the backup is read.
        let typed = password
        password = ""
        if let locked { open(locked, password: typed) }
      }
      Button("Cancel", role: .cancel) { password = "" }
    } message: {
      Text(wasWrong ? BackupError.wrongPassword.localizedDescription : BackupError.needsPassword.localizedDescription)
    }
    .alert(problem?.title ?? "", isPresented: Binding { problem != nil } set: { if !$0 { problem = nil } }, presenting: problem) { _ in
      Button("OK") {}
    } message: {
      Text($0.message)
    }
    .alert("Exported", isPresented: Binding { exported != nil } set: { if !$0 { exported = nil } }, presenting: exported) { report in
      Button("Show in Files") { FilesApp.show(report.folder) }
      Button("OK", role: .cancel) {}
    } message: { report in
      Text(exportSummary(report))
    }
    .task { checkHealth() }
  }

  private var moving: some View {
    Section {
      Menu {
        ForEach(TorrentClient.allCases) { client in
          Button(client.name) {
            self.client = client
            picksClientFolder = true
          }
        }
      } label: {
        Label("Move In From Another App…", systemImage: "square.and.arrow.down.on.square")
      }
      .fileImporter(isPresented: $picksClientFolder, allowedContentTypes: [.folder]) { result in
        if case .success(let url) = result { scan(client, at: url) }
      }
      Button("Export Transfers…", systemImage: "square.and.arrow.up.on.square") { picksExportFolder = true }
        .fileImporter(isPresented: $picksExportFolder, allowedContentTypes: [.folder]) { result in
          if case .success(let url) = result { export(to: url) }
        }
    } header: {
      Text("Moving")
    } footer: {
      Text(
        "Moving in reads the list of qBittorrent, Transmission, Deluge or µTorrent and changes nothing of theirs. Copy the app’s folder from your computer into Files first, with the downloaded files, and choose it here: qBittorrent keeps its list in BT_backup, Transmission in the folder with resume and torrents, Deluge in its state folder, and µTorrent beside resume.dat. Exporting writes the torrent files, a list of magnet links and a list for spreadsheets into a new folder."
      )
    }
    .disabled(backups.work != nil)
  }

  private var repair: some View {
    Section {
      if let isHealthy {
        Label {
          Text(isHealthy ? "The library is in order." : "The library is damaged.")
        } icon: {
          Image(systemName: isHealthy ? "checkmark.seal" : "exclamationmark.triangle.fill").foregroundStyle(isHealthy ? Color.secondary : Color.orange)
        }
      }
      Button("Repair Library…", systemImage: "wrench.and.screwdriver", role: .destructive) { isRepairing = true }
    } header: {
      Text("Repair")
    } footer: {
      Text("Only for a damaged list of transfers. Swirl rebuilds it from what’s left of it, the newest automatic backups and the torrent files you choose.")
    }
    .disabled(backups.work != nil)
  }

  // MARK: Doing

  private func checkHealth() {
    Task { isHealthy = await backups.libraryIsHealthy() }
  }

  /// Reads and checks the whole backup, asking for its password where it has one.
  private func open(_ url: URL, password: String?) {
    Task {
      do {
        preview = try await backups.open(url, password: password)
      } catch let error as BackupError where error == .needsPassword || error == .wrongPassword {
        if error == .wrongPassword { Haptics.play(.failure) }
        wasWrong = error == .wrongPassword
        self.password = ""
        locked = url
      } catch {
        show(String(localized: "Couldn’t Open the Backup"), error)
      }
    }
  }

  /// Reads the other app's list. The folder says which app it's from, if it can; otherwise the person's choice counts.
  private func scan(_ client: TorrentClient, at folder: URL) {
    Task {
      let detected = await Task.detached {
        let scoped = folder.startAccessingSecurityScopedResource()
        defer { if scoped { folder.stopAccessingSecurityScopedResource() } }
        return TorrentClient.detect(folder)
      }.value
      do {
        scanned = ScannedList(scan: try await backups.scan(detected ?? client, at: folder))
      } catch {
        show(String(localized: "Couldn’t Read the List"), error)
      }
    }
  }

  private func export(to folder: URL) {
    Task {
      do {
        exported = try await backups.export(to: folder)
        Haptics.play(.success)
      } catch {
        show(String(localized: "Couldn’t Export the Transfers"), error)
      }
    }
  }

  private func exportSummary(_ report: ExportReport) -> String {
    var lines = [String(localized: "Torrent files: \(report.torrentFiles)")]
    if report.linksOnly > 0 { lines.append(String(localized: "Only as magnet links: \(report.linksOnly)")) }
    lines += report.problems.prefix(5)
    return lines.joined(separator: "\n")
  }

  private func show(_ title: String, _ error: any Error) {
    // Stopping on purpose isn't a problem.
    if error is CancellationError { return }
    if case BackupError.cancelled? = error as? BackupError { return }
    Haptics.play(.failure)
    problem = Problem(title: title, message: error.localizedDescription)
  }
}

/// Copies that Swirl makes by itself, where they go, the password they have, and the ones there are.
private struct AutomaticBackupsSection: View {
  @Environment(BackupStore.self) private var backups
  @Environment(AppSettings.self) private var settings
  let restore: (URL) -> Void
  @State private var picksFolder = false
  @State private var isSettingPassword = false
  @State private var password = ""
  @State private var repeated = ""
  @State private var problem: String?

  var body: some View {
    @Bindable var settings = settings
    Section {
      Toggle("Back up automatically", isOn: $settings.backsUpAutomatically.animation(Motion.considerate(Motion.regular)))
      if settings.backsUpAutomatically {
        NumberRow(title: "Days between copies", value: $settings.backupInterval, range: 1...30)
        NumberRow(title: "Copies to keep", value: $settings.backupCopies, range: 1...50)
        Menu {
          Button("Inside Swirl", systemImage: settings.backupFolderPath.isEmpty ? "checkmark" : "internaldrive") {
            settings.backupFolderPath = ""
            backups.refreshCopies()
          }
          Button("Choose Folder…", systemImage: "folder.badge.questionmark") { picksFolder = true }
        } label: {
          MenuRowLabel(title: "Saved In", value: folderName)
        }
        .fileImporter(isPresented: $picksFolder, allowedContentTypes: [.folder]) { result in
          guard case .success(let url) = result else { return }
          FolderAccess.remember(url)
          settings.backupFolderPath = url.path
          backups.refreshCopies()
        }
        if backups.hasAutomaticPassword {
          Button("Change the Password…") { askForPassword() }
          Button("Remove the Password", role: .destructive) { setPassword(nil) }
        } else {
          Button("Set a Password…") { askForPassword() }
        }
      }
      if let problem = problem ?? backups.automaticProblem { NoticeLabel(text: problem) }
      Button("Make a Copy Now", systemImage: "plus.square.on.square") { makeCopy() }
        .disabled(backups.work != nil)
    } header: {
      Text("Automatic Backups")
    } footer: {
      Text(
        backups.hasAutomaticPassword
          ? "Only while Swirl is open, when something changed since the last copy. They’re encrypted with their password, which this device keeps in its encrypted store, and also keep your cloud connections and logins."
          : "Only while Swirl is open, when something changed since the last copy. Without a password they leave out your cloud connections and logins. They stay out of the device’s own backup, as the library does unless you include it on the Privacy page."
      )
    }
    .alert("Password for Automatic Backups", isPresented: $isSettingPassword) {
      SecureField("Password", text: $password)
      SecureField("Repeat Password", text: $repeated)
      Button("Save") {
        // Typed passwords don't stay here: the device's encrypted store keeps it.
        let typed = password, again = repeated
        password = ""
        repeated = ""
        guard !typed.isEmpty else { return }
        guard typed == again else { return problem = String(localized: "The two passwords aren’t the same.") }
        setPassword(typed)
      }
      Button("Cancel", role: .cancel) {
        password = ""
        repeated = ""
      }
    } message: {
      Text("Keep it somewhere safe. Without it, these backups can’t be opened on another device.")
    }
    .onAppear { backups.refreshCopies() }
    if !backups.copies.isEmpty {
      Section("Copies") {
        ForEach(backups.copies) { copy in
          Menu {
            Button("Restore…", systemImage: "clock.arrow.circlepath") { restore(copy.url) }
            Button("Share…", systemImage: "square.and.arrow.up") { ShareSheet.present([copy.url]) }
          } label: {
            HStack {
              VStack(alignment: .leading, spacing: 2) {
                Text(copy.date.formatted(date: .abbreviated, time: .shortened)).foregroundStyle(Color.primary)
                Text(Format.bytes(copy.size)).font(.footnote).monospacedDigit().foregroundStyle(.secondary)
              }
              Spacer(minLength: 8)
              Image(systemName: "ellipsis.circle").foregroundStyle(.tint).accessibilityHidden(true)
            }
            .contentShape(.rect)
          }
        }
      }
    }
  }

  private var folderName: String {
    settings.backupFolderPath.isEmpty
      ? String(localized: "Inside Swirl") : FilesApp.name(of: URL(filePath: settings.backupFolderPath, directoryHint: .isDirectory))
  }

  private func askForPassword() {
    password = ""
    repeated = ""
    problem = nil
    isSettingPassword = true
  }

  private func setPassword(_ new: String?) {
    Task {
      do {
        try await backups.setAutomaticPassword(new)
        problem = nil
        Haptics.play(.success)
      } catch {
        problem = error.localizedDescription
        Haptics.play(.failure)
      }
    }
  }

  private func makeCopy() {
    problem = nil
    Task {
      do {
        _ = try await backups.makeAutomaticCopy()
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

/// What's under way with backups, how far it got, and a way to stop it.
struct BackupWorkRow: View {
  @Environment(BackupStore.self) private var backups
  let work: BackupStore.Work

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack(alignment: .firstTextBaseline) {
        Text(Self.title(of: work.kind)).font(.headline)
        Spacer(minLength: 8)
        Button("Stop") {
          Haptics.play(.tick)
          backups.cancel()
        }
        .buttonStyle(.borderless)
      }
      Group {
        if let progress = work.progress, progress.total > 0 {
          ProgressView(value: Double(min(progress.done, progress.total)), total: Double(progress.total)) {
            EmptyView()
          } currentValueLabel: {
            Text("\(min(progress.done, progress.total)) of \(progress.total)").monospacedDigit()
          }
        } else {
          ProgressView().frame(maxWidth: .infinity, alignment: .leading)
        }
        if let item = work.progress?.item { Text(verbatim: item).font(.footnote).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle) }
      }
      .accessibilityElement(children: .combine)
    }
    .padding(.vertical, 4)
  }

  static func title(of kind: BackupStore.Work.Kind) -> String {
    switch kind {
    case .backup: String(localized: "Backing Up…")
    case .automatic: String(localized: "Making an Automatic Backup…")
    case .opening: String(localized: "Opening the Backup…")
    case .restore: String(localized: "Restoring…")
    case .scan: String(localized: "Reading the Other App’s List…")
    case .importing: String(localized: "Moving In…")
    case .export: String(localized: "Exporting…")
    case .repair: String(localized: "Repairing the Library…")
    }
  }
}

/// Where the folders of another device or app are on this one, each chosen in the Files app, and where the rest go.
struct FolderMappingSection: View {
  @Binding var mappings: [FolderMapping]
  /// Nil is the usual download folder.
  @Binding var fallback: String?
  @State private var target: Int?
  @State private var isPicking = false

  var body: some View {
    Section {
      ForEach(mappings.indices, id: \.self) { index in
        let mapping = mappings[index]
        VStack(alignment: .leading, spacing: 4) {
          Text(verbatim: mapping.from).font(.footnote.monospaced()).foregroundStyle(.secondary).lineLimit(2).truncationMode(.middle)
          HStack {
            Label {
              Text(FilesApp.name(of: URL(filePath: mapping.to, directoryHint: .isDirectory)))
            } icon: {
              Image(systemName: "arrow.turn.down.right").foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            Button("Choose…") {
              target = index
              isPicking = true
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(String(localized: "Choose the folder for \(mapping.from)"))
          }
        }
      }
      FolderChoiceRow(title: "Other Folders", none: String(localized: "Downloads folder"), path: $fallback)
    } header: {
      Text("Folders")
    } footer: {
      Text("Where the other device’s folders are on this one. Files that aren’t found there are downloaded again.")
    }
    .fileImporter(isPresented: $isPicking, allowedContentTypes: [.folder]) { result in
      guard case .success(let url) = result, let index = target, mappings.indices.contains(index) else { return }
      FolderAccess.remember(url)
      mappings[index].to = url.path
    }
  }
}
