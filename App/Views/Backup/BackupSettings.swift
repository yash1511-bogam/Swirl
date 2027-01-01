import AppKit
import SwiftUI
import TorrentEngine
import UniformTypeIdentifiers

extension UTType {
  /// Swirl's backups, by their ending. Any file can be chosen too, since the engine checks what it is.
  @MainActor static var swirlBackup: UTType { UTType(filenameExtension: BackupStore.fileExtension, conformingTo: .data) ?? .data }
}

/// What the File menu asks of Settings › Backup & Moving, which does it once it's open.
@Observable
@MainActor
final class BackupRequests {
  static let shared = BackupRequests()
  enum Action: Hashable { case backUp, restore, moveIn, export }
  var pending: Action?
}

/// File › Back Up Now…, Restore from Backup…, Move In from Another App… and Export Transfers….
struct BackupCommands: View {
  @Environment(\.openWindow) private var openWindow

  var body: some View {
    Button("Back Up Now…") { ask(.backUp) }
    Button("Restore from Backup…") { ask(.restore) }
    Divider()
    Button("Move In from Another App…") { ask(.moveIn) }
    Button("Export Transfers…") { ask(.export) }
    Divider()
  }

  private func ask(_ action: BackupRequests.Action) {
    BackupRequests.shared.pending = action
    SettingsOpener.open(.backup, with: openWindow)
  }
}

/// Settings › Backup & Moving: a backup now, automatic copies, restoring, moving in from other apps, moving out, and
/// repairing the library.
struct BackupSettings: View {
  @Environment(BackupStore.self) private var backups
  @Environment(AppSettings.self) private var settings
  @Environment(TorrentStore.self) private var store
  @AppStorage("moveInClient") private var client: TorrentClient = .qBittorrent
  @State private var showsBackUp = false
  @State private var asksAutomaticPassword = false
  @State private var opening: OpeningBackup?
  @State private var preview: BackupPreview?
  @State private var scan: ImportScanBox?
  @State private var isRepairing = false
  @State private var isHealthy: Bool?
  @State private var notice: Notice?
  private let requests = BackupRequests.shared

  /// A finished task's outcome, or what went wrong.
  struct Notice: Identifiable {
    let id = UUID()
    var title: String
    var message: String
  }

  /// A backup that needs its password before it can be read.
  struct OpeningBackup: Identifiable {
    let id = UUID()
    var url: URL
    var isRetry: Bool
  }

  var body: some View {
    @Bindable var settings = settings
    let isBusy = backups.work != nil
    SettingsForm {
      if let work = backups.work { BackupWorkSection(work: work) }

      CardSection {
        LabeledContent {
          Button("Back Up Now…") { showsBackUp = true }.disabled(isBusy)
        } label: {
          Text("Everything in one file")
          // A paired server's transfers may be shown, which a backup of this Mac doesn't have.
          if store.remote == nil { Text("Transfers: \(store.torrents.count)") }
        }
      } header: {
        Text("Back Up")
      } footer: {
        Text(
          "The transfers with their progress, the categories and their rules, the queue’s plans, the feeds and every setting. With a password of its own, the backup is encrypted and also keeps the cloud connections, the feeds’ logins and the proxy’s password."
        )
        .foregroundStyle(.secondary)
      }

      CardSection {
        Toggle("Back up automatically", isOn: $settings.backsUpAutomatically)
        if settings.backsUpAutomatically {
          Stepper("Days between backups: \(settings.backupInterval)", value: $settings.backupInterval, in: 1...30)
          Stepper("Backups kept: \(settings.backupCopies)", value: $settings.backupCopies, in: 1...50)
          LabeledContent("Where") {
            Menu(settings.backupFolderPath.isEmpty ? String(localized: "Swirl’s Own Folder") : FileManager.default.displayName(atPath: settings.backupFolderPath)) {
              Button("Swirl’s Own Folder") { setFolder(nil) }
              Button("Choose Folder…", systemImage: "folder") { chooseAutomaticFolder() }
              Divider()
              Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([backups.automaticFolder]) }
            }
            .fixedSize()
            .help(backups.automaticFolder.path)
          }
          LabeledContent("Password") {
            HStack {
              Text(backups.hasAutomaticPassword ? "Encrypted" : "None").foregroundStyle(.secondary)
              Button(backups.hasAutomaticPassword ? "Change…" : "Set…") { asksAutomaticPassword = true }
              if backups.hasAutomaticPassword {
                Button("Remove") { setAutomaticPassword(nil) }
              }
            }
          }
          if let problem = backups.automaticProblem { ProblemLabel(text: problem, isWarning: true) }
        }
        ForEach(backups.copies.prefix(5)) { copy in
          HStack {
            Image(systemName: "doc").foregroundStyle(.secondary).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
              Text(copy.date, format: .dateTime.day().month().year().hour().minute())
              Text(Format.bytes(copy.size)).font(.caption).foregroundStyle(.secondary)
            }
            .accessibilityElement(children: .combine)
            Spacer()
            Button("Restore…") { open(copy.url) }.disabled(isBusy)
            Button("Show in Finder", systemImage: "magnifyingglass") { NSWorkspace.shared.activateFileViewerSelecting([copy.url]) }
              .labelStyle(.iconOnly)
              .buttonStyle(.borderless)
              .help("Show in Finder")
          }
        }
        if settings.backsUpAutomatically {
          HStack {
            Spacer()
            Button("Make One Now") { makeAutomaticCopy() }.disabled(isBusy)
          }
        }
      } header: {
        Text("Automatic Backups")
      } footer: {
        Text(
          backups.hasAutomaticPassword
            ? "While Swirl is open, when something changed. Older ones go once there are more. With the password, they keep the connections’ keys too."
            : "While Swirl is open, when something changed. Older ones go once there are more. Without a password, they leave out the connections’ keys and passwords."
        )
        .foregroundStyle(.secondary)
      }

      CardSection {
        LabeledContent("From a backup") {
          Button("Restore…") { chooseBackup() }.disabled(isBusy)
        }
        if backups.waitsForRestart {
          ProblemLabel(text: String(localized: "Settings and feeds from a restore come back when Swirl opens again."), isWarning: true)
          HStack {
            Spacer()
            Button("Quit Swirl") { NSApp.terminate(nil) }
          }
        }
      } header: {
        Text("Restore")
      } footer: {
        Text("The whole file is checked first, and you see what’s in it before anything changes. Folders and cloud connections of another device can be matched with this Mac’s.")
          .foregroundStyle(.secondary)
      }

      CardSection {
        Picker("App", selection: $client) {
          ForEach(TorrentClient.allCases) { Text($0.name).tag($0) }
        }
        LabeledContent("Its list of transfers") {
          Button("Choose Its Folder…") { chooseImportFolder() }.disabled(isBusy)
        }
      } header: {
        Text("Move In from Another App")
      } footer: {
        Text("Folders, labels, categories, ratios, the files you chose and the progress come along, after a preview. Swirl only reads the other app’s files. Quit it first, so that the two never write the same files.")
          .foregroundStyle(.secondary)
      }

      CardSection {
        LabeledContent("Torrent files and a list") {
          Button("Export…") { export() }.disabled(isBusy || (store.remote == nil && store.torrents.isEmpty))
        }
      } header: {
        Text("Move Out")
      } footer: {
        Text("A new folder with every transfer’s torrent file, a text file with their magnet links, and a list for a spreadsheet.")
          .foregroundStyle(.secondary)
      }

      CardSection {
        LabeledContent {
          Button("Repair Library…") { isRepairing = true }.disabled(isBusy)
        } label: {
          Text("Library")
          switch isHealthy {
          case true?: Text("It can be read and saved.")
          case false?: Text("Parts of it can’t be read.").foregroundStyle(.orange)
          case nil: Text("Looking…")
          }
        }
      } header: {
        Text("Repair")
      } footer: {
        Text("Only when transfers are missing or the library is damaged. Swirl keeps what can still be read, puts a damaged library aside, and brings back the rest from the automatic backups and from torrent files you choose.")
          .foregroundStyle(.secondary)
      }
    }
    .task {
      backups.refreshCopies()
      isHealthy = await backups.libraryIsHealthy()
    }
    .onChange(of: requests.pending, initial: true) { _, action in
      guard let action else { return }
      requests.pending = nil
      // Once the window is in front, for the panels it opens.
      Task { @MainActor in handle(action) }
    }
    .appSheet(isPresented: $showsBackUp) { BackUpSheet { notice = $0 } }
    .appSheet(isPresented: $asksAutomaticPassword) {
      PasswordSheet(
        title: "Password for Automatic Backups", message: "Automatic backups are encrypted with it. Swirl keeps it in this Mac’s encrypted store.",
        action: "Set Password", confirms: true
      ) { setAutomaticPassword($0) }
    }
    .appSheet(item: $opening) { item in
      PasswordSheet(
        title: "This Backup Has a Password", message: item.isRetry ? "The password isn’t right. Try again." : "Type the password it was made with.",
        action: "Open", confirms: false
      ) { open(item.url, password: $0) }
    }
    .appSheet(item: $preview) { RestoreSheet(preview: $0) }
    .appSheet(item: $scan) { MoveInSheet(scan: $0.scan) }
    .confirmationDialog("Repair the Library?", isPresented: $isRepairing) {
      Button("Repair") { repair(withTorrentFiles: false) }
      Button("Repair with Torrent Files…") { repair(withTorrentFiles: true) }
      Button("Cancel", role: .cancel) {}
    } message: {
      Text("Transfers that can’t be found in the library, the automatic backups or the torrent files stay lost from the list, but their files stay where they are. A damaged library is kept beside the new one.")
    }
    .alert(item: $notice) { notice in
      Alert(title: Text(notice.title), message: Text(notice.message))
    }
  }

  // MARK: Doing it

  private func handle(_ action: BackupRequests.Action) {
    guard backups.work == nil else { return }
    switch action {
    case .backUp: showsBackUp = true
    case .restore: chooseBackup()
    case .moveIn: chooseImportFolder()
    case .export: export()
    }
  }

  private func show(_ error: any Error, title: String) {
    if error is CancellationError || (error as? BackupError) == .cancelled { return }
    notice = Notice(title: title, message: error.localizedDescription)
  }

  private func setFolder(_ url: URL?) {
    settings.backupFolderPath = url?.path ?? ""
    backups.refreshCopies()
  }

  private func chooseAutomaticFolder() {
    let start = settings.backupFolderPath.isEmpty ? settings.downloadFolder : URL(filePath: settings.backupFolderPath, directoryHint: .isDirectory)
    if let url = FolderAccess.choose(startingAt: start, message: String(localized: "Choose where automatic backups go.")) { setFolder(url) }
  }

  private func setAutomaticPassword(_ password: String?) {
    Task {
      do { try await backups.setAutomaticPassword(password) } catch { show(error, title: String(localized: "Couldn’t Keep the Password")) }
    }
  }

  private func makeAutomaticCopy() {
    Task {
      do {
        let copy = try await backups.makeAutomaticCopy()
        notice = Notice(title: String(localized: "Backed Up"), message: String(localized: "A new automatic backup of \(Format.bytes(copy.size)) is in its folder."))
      } catch {
        show(error, title: String(localized: "Couldn’t Back Up"))
      }
    }
  }

  private func chooseBackup() {
    let panel = NSOpenPanel()
    panel.allowedContentTypes = [.swirlBackup]
    panel.allowsOtherFileTypes = true
    panel.canChooseDirectories = false
    panel.message = String(localized: "Choose a Swirl backup to restore.")
    panel.prompt = String(localized: "Open")
    panel.directoryURL = backups.automaticFolder
    guard panel.runModal() == .OK, let url = panel.url else { return }
    open(url)
  }

  private func open(_ url: URL, password: String? = nil) {
    Task {
      do {
        preview = try await backups.open(url, password: password)
      } catch BackupError.needsPassword {
        opening = OpeningBackup(url: url, isRetry: false)
      } catch BackupError.wrongPassword {
        opening = OpeningBackup(url: url, isRetry: true)
      } catch {
        show(error, title: String(localized: "Couldn’t Open the Backup"))
      }
    }
  }

  private func chooseImportFolder() {
    let panel = NSOpenPanel()
    panel.canChooseDirectories = true
    panel.canChooseFiles = false
    panel.showsHiddenFiles = true
    panel.message = String(localized: "Choose the folder where \(client.name) keeps its list of transfers.")
    panel.prompt = String(localized: "Choose")
    let home = URL(filePath: Self.realHome, directoryHint: .isDirectory)
    panel.directoryURL = client.usualFolders.map { home.appending(path: $0, directoryHint: .isDirectory) }.first { FileManager.default.fileExists(atPath: $0.path) }
      ?? home.appending(path: client.usualFolders.first ?? "", directoryHint: .isDirectory)
    guard panel.runModal() == .OK, let folder = panel.url else { return }
    // The folder says which app's list it has, also when another one was chosen above.
    let found = TorrentClient.detect(folder) ?? client
    if found != client { client = found }
    Task {
      do {
        scan = ImportScanBox(scan: try await backups.scan(found, at: folder))
      } catch {
        show(error, title: String(localized: "Couldn’t Read \(found.name)’s List"))
      }
    }
  }

  /// The home folder itself, not the app's container, where other apps keep their lists.
  static var realHome: String {
    guard let entry = getpwuid(getuid()), let directory = entry.pointee.pw_dir else { return NSHomeDirectory() }
    return String(cString: directory)
  }

  private func export() {
    let panel = NSOpenPanel()
    panel.canChooseDirectories = true
    panel.canChooseFiles = false
    panel.canCreateDirectories = true
    panel.message = String(localized: "Choose where the folder with the torrent files and the lists goes.")
    panel.prompt = String(localized: "Export")
    guard panel.runModal() == .OK, let folder = panel.url else { return }
    Task {
      do {
        let report = try await backups.export(to: folder)
        var lines = [String(localized: "Torrent files: \(report.torrentFiles)"), String(localized: "Only as magnet links: \(report.linksOnly)")]
        lines += report.problems.prefix(10)
        notice = Notice(title: String(localized: "Exported"), message: lines.joined(separator: "\n"))
        NSWorkspace.shared.activateFileViewerSelecting([report.folder])
      } catch {
        show(error, title: String(localized: "Couldn’t Export"))
      }
    }
  }

  private func repair(withTorrentFiles: Bool) {
    var torrents: [URL] = []
    if withTorrentFiles {
      let panel = NSOpenPanel()
      panel.canChooseDirectories = true
      panel.canChooseFiles = false
      panel.allowsMultipleSelection = true
      panel.message = String(localized: "Choose folders with torrent files. Their downloads are looked for in the downloads folder.")
      panel.prompt = String(localized: "Repair")
      guard panel.runModal() == .OK else { return }
      torrents = panel.urls
    }
    Task {
      do {
        let report = try await backups.repair(torrentFolders: torrents, dataFolders: torrents)
        var lines = [
          String(localized: "From the library: \(report.fromLibrary)"), String(localized: "From backups: \(report.fromBackups)"),
          String(localized: "From torrent files: \(report.fromTorrentFiles)"),
        ]
        if report.lost > 0 { lines.append(String(localized: "Couldn’t be read: \(report.lost)")) }
        if report.wasDamaged, let aside = report.setAside { lines.append(String(localized: "The damaged library is kept as “\(aside.lastPathComponent)”.")) }
        lines += report.details.problems.prefix(10)
        notice = Notice(title: String(localized: "Library Repaired"), message: lines.joined(separator: "\n"))
        isHealthy = await backups.libraryIsHealthy()
      } catch {
        show(error, title: String(localized: "Couldn’t Repair the Library"))
      }
    }
  }
}

/// An `ImportScan` for a sheet, which needs something to tell sheets apart.
struct ImportScanBox: Identifiable {
  let id = UUID()
  let scan: ImportScan
}

/// What's under way with backups, with Stop, in a section of its own.
struct BackupWorkSection: View {
  let work: BackupStore.Work

  var body: some View {
    CardSection { BackupWorkRow(work: work) }
  }
}

/// What's under way with backups, with Stop.
struct BackupWorkRow: View {
  @Environment(BackupStore.self) private var backups
  let work: BackupStore.Work

  var body: some View {
    Group {
      VStack(alignment: .leading, spacing: 6) {
        HStack {
          Text(Self.title(of: work.kind)).font(.headline)
          Spacer()
          Button("Stop") { backups.cancel() }
        }
        if let progress = work.progress, progress.total > 0 {
          ProgressView(value: Double(progress.done), total: Double(max(progress.total, progress.done)))
        } else {
          ProgressView().progressViewStyle(.linear)
        }
        if let progress = work.progress {
          Text(Self.describe(progress)).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
        }
      }
      .accessibilityElement(children: .contain)
    }
  }

  static func title(of kind: BackupStore.Work.Kind) -> String {
    switch kind {
    case .backup: String(localized: "Backing Up")
    case .automatic: String(localized: "Making an Automatic Backup")
    case .opening: String(localized: "Opening the Backup")
    case .restore: String(localized: "Restoring")
    case .scan: String(localized: "Reading the Other App’s List")
    case .importing: String(localized: "Moving In")
    case .export: String(localized: "Exporting")
    case .repair: String(localized: "Repairing the Library")
    }
  }

  static func describe(_ progress: BackupProgress) -> String {
    let counted = progress.total > 0 ? " \(progress.done.formatted()) / \(progress.total.formatted())" : ""
    let stage: String =
      switch progress.stage {
      case .preparing: String(localized: "Getting ready")
      case .writing: String(localized: "Writing")
      case .reading: String(localized: "Reading")
      case .checking: String(localized: "Checking files")
      case .adding: String(localized: "Adding transfers")
      case .exporting: String(localized: "Writing torrent files")
      case .repairing: String(localized: "Repairing")
      }
    return [stage + counted, progress.item].compactMap { $0 }.joined(separator: " · ")
  }
}

/// Back Up Now: with a password or without, and where the file goes.
struct BackUpSheet: View {
  @Environment(BackupStore.self) private var backups
  @Environment(\.dismiss) private var dismiss
  let done: (BackupSettings.Notice) -> Void
  @State private var usesPassword = false
  @State private var password = ""
  @State private var repeated = ""
  @State private var problem: String?

  private var isReady: Bool { !usesPassword || (!password.isEmpty && password == repeated) }

  var body: some View {
    VStack(spacing: 0) {
      Form {
        Section {
          Toggle("Protect with a password", isOn: $usesPassword)
          if usesPassword {
            SecureField("Password", text: $password)
            SecureField("Again", text: $repeated)
            if !repeated.isEmpty, password != repeated { ProblemLabel(text: String(localized: "The two passwords aren’t the same."), isWarning: true) }
            if !password.isEmpty, password.count < 8 { ProblemLabel(text: String(localized: "A short password is easy to guess."), isWarning: true) }
          }
        } footer: {
          Text(
            usesPassword
              ? "Everything in it is encrypted, also the cloud connections, the feeds’ logins and the proxy’s password. Nobody can open it without the password, and nobody can help if it’s lost."
              : "Without a password, the cloud connections, the feeds’ logins and the proxy’s password stay out. The torrents are in it, also the keys of private trackers in their addresses."
          )
          .foregroundStyle(.secondary)
        }
        if let work = backups.work, work.kind == .backup {
          Section { BackupWorkRow(work: work) }
        }
        if let problem { Section { ProblemLabel(text: problem) } }
      }
      .formStyle(.grouped)
      Divider()
      HStack {
        Spacer()
        Button("Cancel", role: .cancel) {
          if backups.work?.kind == .backup { backups.cancel() }
          dismiss()
        }
        .keyboardShortcut(.cancelAction)
        Button("Back Up…") { backUp() }
          .keyboardShortcut(.defaultAction)
          .disabled(!isReady || backups.work != nil)
      }
      .padding()
    }
    .frame(width: 480)
    .fixedSize(horizontal: false, vertical: true)
  }

  private func backUp() {
    let panel = NSSavePanel()
    panel.allowedContentTypes = [.swirlBackup]
    panel.nameFieldStringValue = "\(BackupStore.fileName(for: Date())).\(BackupStore.fileExtension)"
    panel.canCreateDirectories = true
    guard panel.runModal() == .OK, let target = panel.url else { return }
    problem = nil
    let password = usesPassword ? password : nil
    Task {
      // It's written in the app's own folder first: the sandbox only opens the file that was chosen, not the folder around it.
      let temporary = backups.temporaryURL()
      do {
        let summary = try await backups.backUp(to: temporary, password: password)
        try await Task.detached {
          let files = FileManager.default
          if files.fileExists(atPath: target.path) { try files.removeItem(at: target) }
          try files.moveItem(at: temporary, to: target)
        }.value
        done(
          BackupSettings.Notice(
            title: String(localized: "Backed Up"),
            message: String(localized: "Transfers: \(summary.transfers). \(Format.bytes(summary.bytes)) in “\(target.lastPathComponent)”.")))
        dismiss()
      } catch {
        try? FileManager.default.removeItem(at: temporary)
        if error is CancellationError || (error as? BackupError) == .cancelled { return }
        problem = error.localizedDescription
      }
    }
  }
}

/// Asks for a password, once or twice.
struct PasswordSheet: View {
  @Environment(\.dismiss) private var dismiss
  let title: LocalizedStringKey
  let message: LocalizedStringKey
  let action: LocalizedStringKey
  let confirms: Bool
  let done: (String) -> Void
  @State private var password = ""
  @State private var repeated = ""

  private var isReady: Bool { !password.isEmpty && (!confirms || password == repeated) }

  var body: some View {
    VStack(spacing: 0) {
      Form {
        Section {
          SecureField("Password", text: $password)
          if confirms {
            SecureField("Again", text: $repeated)
            if !repeated.isEmpty, password != repeated { ProblemLabel(text: String(localized: "The two passwords aren’t the same."), isWarning: true) }
          }
        } header: {
          Text(title)
        } footer: {
          Text(message).foregroundStyle(.secondary)
        }
      }
      .formStyle(.grouped)
      Divider()
      HStack {
        Spacer()
        Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
        Button(action) {
          done(password)
          dismiss()
        }
        .keyboardShortcut(.defaultAction)
        .disabled(!isReady)
      }
      .padding()
    }
    .frame(width: 420)
    .fixedSize(horizontal: false, vertical: true)
  }
}
