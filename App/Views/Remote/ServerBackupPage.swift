import RemoteModel
import SwiftUI
import TorrentEngine

extension View {
  /// Backup & Moving while a server is shown: its backups and moving in, in place of this device's (ServerBackupPage). This
  /// device's own backups are made while it's shown again.
  func serverBackups() -> some View { modifier(ServerBackupScope()) }
}

private struct ServerBackupScope: ViewModifier {
  @Environment(TorrentStore.self) private var store

  func body(content: Content) -> some View {
    if let mirror = store.shownMirror { ServerBackupPage(mirror: mirror) } else { content }
  }
}

/// Backup & Moving of the shown server: backups made and kept there, its automatic copies, restoring one with a clear
/// warning, moving in from another app on the server, exporting its transfers and repairing its library. Every file and folder
/// is the server's: typed, or one of those it's known to let other devices name, and it only takes those it allows. A backup made
/// from afar is always encrypted with a password the person gives, so that it's never in the clear on the server's disk.
struct ServerBackupPage: View {
  let mirror: ServerMirror
  @State private var folder = ""
  @State private var password = ""
  @State private var repeated = ""
  @State private var openPath = ""
  @State private var openPassword = ""
  @State private var automaticFolder = ""
  @State private var automaticPassword = ""
  @State private var exportFolder = ""
  @State private var client: TorrentClient = .qBittorrent
  @State private var clientFolder = ""
  @State private var restoring: OpenedBackup?
  @State private var moving: ScannedList?
  @State private var isHealthy: Bool?
  @State private var isWorking = false
  @State private var notice: PageNotice?
  /// A folder of torrent files on the server for a repair, or nothing.
  @State private var repairFolder = ""

  struct OpenedBackup: Identifiable {
    let id = UUID()
    let preview: RemoteStates.BackupPreview
  }

  struct ScannedList: Identifiable {
    let id = UUID()
    let scan: RemoteStates.ImportScan
  }

  private var pages: ServerMirrorPages { mirror.pages }

  var body: some View {
    let state = pages.backups
    let known = pages.knownFolders
    let canManage = pages.may("backup.create")
    SettingsForm {
      PageSection {
        ServerOnlyNote(
          text: String(localized: "Backups of “\(pages.name)” are made and kept on the server. Its folders and files are named here, and it only takes those it lets other devices name."))
        if !canManage { Text(ServerPageWords.needsManage).foregroundStyle(.secondary) }
        if state?.waitsForRestart == true {
          Label("“\(pages.name)” takes the restored settings and feeds when it starts again.", systemImage: "arrow.clockwise.circle")
            .foregroundStyle(.orange)
        }
      }
      if let work = state?.work { workSection(work) }
      backUpSection(known, canManage: canManage)
      automaticSection(state, known: known)
      restoreSection(state, known: known, canManage: canManage)
      moveInSection(known, canManage: canManage)
      exportSection(known, canManage: canManage)
      repairSection(known, canManage: canManage)
    }
    .sheet(item: $restoring) { opened in ServerRestoreSheet(mirror: mirror, preview: opened.preview) { notice = $0 } }
    .sheet(item: $moving) { scanned in ServerMoveInSheet(mirror: mirror, scan: scanned.scan) { notice = $0 } }
    .pageNotice($notice)
    .onAppear {
      #if os(macOS)
      // The File menu's requests are about this Mac's own backups, which aren't the ones shown now.
      BackupRequests.shared.pending = nil
      #endif
      if folder.isEmpty { folder = mirror.settings.downloadFolderPath }
      if exportFolder.isEmpty { exportFolder = mirror.settings.downloadFolderPath }
      if automaticFolder.isEmpty { automaticFolder = mirror.settings.backupFolderPath }
    }
  }

  // MARK: Sections

  private func workSection(_ work: RemoteStates.Backups.Work) -> some View {
    PageSection {
      HStack {
        Text(Self.title(of: work.kind)).font(.headline)
        Spacer()
        Button("Stop") { pages.cancelBackupWork() }
          .disabled(!pages.may("backup.cancel"))
      }
      if work.total > 0 {
        ProgressView(value: Double(min(work.done, work.total)), total: Double(work.total))
      } else {
        ProgressView().progressViewStyle(.linear)
      }
      if let words = Self.describe(work) {
        Text(words).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
      }
    }
    .accessibilityElement(children: .contain)
  }

  private func backUpSection(_ known: [String], canManage: Bool) -> some View {
    PageSection {
      ServerFolderField(title: "Folder", path: $folder, known: known)
      SecureField("Password", text: $password)
      SecureField("Again", text: $repeated)
      if !repeated.isEmpty, password != repeated { ProblemLabel(text: String(localized: "The two passwords aren’t the same."), isWarning: true) }
      if !password.isEmpty, password.count < 8 { ProblemLabel(text: String(localized: "A short password is easy to guess."), isWarning: true) }
      HStack {
        Spacer()
        Button("Back Up Now") { backUp() }
          .disabled(isWorking || pages.backups?.work != nil || password.isEmpty || password != repeated || ServerMirrorPages.serverPath(folder) == nil)
      }
    } header: {
      Text("Back Up Now")
    } footer: {
      Text("A backup made from another device is always encrypted with this password, and so are the cloud connections, the feeds’ logins and the proxy’s password in it. Nobody can open it without the password, and nobody can help if it’s lost.")
        .foregroundStyle(.secondary)
    }
    .disabled(!canManage)
  }

  private func automaticSection(_ state: RemoteStates.Backups?, known: [String]) -> some View {
    let settings = mirror.settings
    let canChange = pages.canChangeSettings
    return PageSection {
      Toggle("Back up automatically", isOn: Binding { settings.backsUpAutomatically } set: { settings.backsUpAutomatically = $0 })
        .disabled(!canChange)
      if settings.backsUpAutomatically {
        Stepper("Every \(settings.backupInterval) days", value: Binding { settings.backupInterval } set: { settings.backupInterval = min(max($0, 1), 30) }, in: 1...30)
          .disabled(!canChange)
        Stepper("Keep \(settings.backupCopies) copies", value: Binding { settings.backupCopies } set: { settings.backupCopies = min(max($0, 1), 50) }, in: 1...50)
          .disabled(!canChange)
      }
      ServerFolderField(title: "Folder", path: $automaticFolder, known: known, prompt: state?.folder ?? "/")
        .disabled(!canChange)
      let typed = ServerMirrorPages.serverPath(automaticFolder)
      let isNew = typed != nil && typed != settings.backupFolderPath
      if isNew || !settings.backupFolderPath.isEmpty {
        HStack {
          Spacer()
          // Back to the folder the server keeps them in by itself, which goes there as a null (ServerMirror.swift).
          if !settings.backupFolderPath.isEmpty {
            Button("Use Swirl’s Own Folder") {
              automaticFolder = ""
              settings.backupFolderPath = ""
            }
          }
          if isNew, let typed { Button("Use This Folder") { settings.backupFolderPath = typed } }
        }
        .disabled(!canChange)
      }
      LabeledContent("Password") {
        Text(state?.automaticCopiesEncrypted == true ? "Encrypted with a password" : "Without a password")
          .foregroundStyle(.secondary)
      }
      HStack {
        SecureField("New password", text: $automaticPassword)
        Button("Set Password") { setAutomaticPassword() }
          .disabled(automaticPassword.isEmpty || isWorking || !pages.may("backup.setPassword"))
      }
      if let problem = state?.automaticProblem { ProblemLabel(text: problem) }
    } header: {
      Text("Automatic Backups")
    } footer: {
      Text("The server makes them by itself and keeps the newest. With a password they’re encrypted, and they also hold the cloud connections, the feeds’ logins and the proxy’s password.")
        .foregroundStyle(.secondary)
    }
  }

  private func restoreSection(_ state: RemoteStates.Backups?, known: [String], canManage: Bool) -> some View {
    PageSection {
      ForEach(state?.copies ?? []) { copy in
        LabeledContent {
          Button("Restore…") { open(copy: copy.name) }
            .disabled(isWorking || !canManage)
        } label: {
          Text(copy.date.formatted(date: .abbreviated, time: .shortened))
          Text(ByteCountFormatter.string(fromByteCount: copy.size, countStyle: .file))
        }
      }
      if state?.copies.isEmpty ?? true {
        Text("No automatic copies yet.").foregroundStyle(.secondary)
      }
      HStack {
        Spacer()
        Button("Make a Copy Now") { makeCopy() }
          .disabled(isWorking || state?.work != nil || !pages.may("backup.makeCopy"))
      }
      ServerFolderField(title: "Backup file", path: $openPath, known: known)
      SecureField("Password, if it has one", text: $openPassword)
      HStack {
        Spacer()
        Button("Open…") { open(path: openPath) }
          .disabled(isWorking || !canManage || ServerMirrorPages.serverPath(openPath) == nil)
      }
    } header: {
      Text("Restore from Backup")
    } footer: {
      Text("Swirl reads the backup first and shows what’s in it. Nothing changes before you restore.").foregroundStyle(.secondary)
    }
  }

  private func moveInSection(_ known: [String], canManage: Bool) -> some View {
    PageSection {
      Picker("App", selection: $client) {
        ForEach(TorrentClient.allCases) { Text($0.name).tag($0) }
      }
      ServerFolderField(title: "Its folder", path: $clientFolder, known: known)
      HStack {
        Spacer()
        Button("Find the App") { detect() }
          .disabled(isWorking || ServerMirrorPages.serverPath(clientFolder) == nil)
        Button("Read Its List…") { scan() }
          .disabled(isWorking || ServerMirrorPages.serverPath(clientFolder) == nil)
      }
    } header: {
      Text("Move In from Another App")
    } footer: {
      Text("From \(client.name) on the server, whose files are only read, never changed. It keeps its list in a folder like this one in a home folder there: \(client.usualFolders.first ?? "")")
        .foregroundStyle(.secondary)
    }
    .disabled(!canManage)
  }

  private func exportSection(_ known: [String], canManage: Bool) -> some View {
    PageSection {
      ServerFolderField(title: "Folder", path: $exportFolder, known: known)
      HStack {
        Spacer()
        Button("Export Transfers") { export() }
          .disabled(isWorking || ServerMirrorPages.serverPath(exportFolder) == nil)
      }
    } header: {
      Text("Export Transfers")
    } footer: {
      Text("A torrent file for each transfer, or a magnet link where there’s no file, into a folder on the server, for another app.").foregroundStyle(.secondary)
    }
    .disabled(!canManage)
  }

  private func repairSection(_ known: [String], canManage: Bool) -> some View {
    PageSection {
      LabeledContent("Library") {
        if let isHealthy {
          Text(isHealthy ? "Whole" : "Damaged").foregroundStyle(isHealthy ? Color.secondary : Color.orange)
        } else {
          Button("Check") { check() }
            .disabled(isWorking || !pages.may("backup.health"))
        }
      }
      if isHealthy == false {
        // Torrent files in a folder there bring back what's missing too, as on Android and the web page.
        ServerFolderField(title: "Torrent files", path: $repairFolder, known: known)
          .disabled(!canManage)
        HStack {
          Spacer()
          Button("Repair the Library") { repair() }
            .disabled(isWorking || !canManage || !pages.may("backup.repair") || !isFolderOrNone(repairFolder))
        }
      }
    } header: {
      Text("Repair")
    } footer: {
      VStack(alignment: .leading, spacing: 4) {
        Text("Repairing sets the damaged list aside and makes it again from what can still be read, the automatic copies and the torrent files.")
        if isHealthy == false {
          Text("A folder on the server with torrent files brings back the missing transfers too. Their downloads are looked for in the server’s download folder.")
        }
      }
      .foregroundStyle(.secondary)
    }
  }

  /// An empty field names no folder; anything else has to be a whole path on the server.
  private func isFolderOrNone(_ text: String) -> Bool {
    text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || ServerMirrorPages.serverPath(text) != nil
  }

  // MARK: Actions

  private func run(_ title: String, _ work: @escaping @MainActor () async throws -> Void) {
    guard !isWorking else { return }
    isWorking = true
    Task {
      defer { isWorking = false }
      do { try await work() } catch { notice = PageNotice(failed: title, error) }
    }
  }

  private func backUp() {
    guard let folder = ServerMirrorPages.serverPath(folder), !password.isEmpty, password == repeated else { return }
    let secret = password
    run(String(localized: "Couldn’t Back Up")) {
      let made = try await pages.backUp(into: folder, password: secret)
      password = ""
      repeated = ""
      let size = ByteCountFormatter.string(fromByteCount: made.bytes, countStyle: .file)
      notice = PageNotice(title: String(localized: "Backed Up on “\(pages.name)”"), message: [made.name, size, String(localized: "Transfers: \(made.transfers)")].joined(separator: "\n"))
    }
  }

  private func setAutomaticPassword() {
    let secret = automaticPassword
    run(String(localized: "Couldn’t Set the Password")) {
      try await pages.setAutomaticPassword(secret)
      automaticPassword = ""
    }
  }

  private func makeCopy() {
    run(String(localized: "Couldn’t Make a Copy")) { try await pages.makeAutomaticCopy() }
  }

  private func open(copy: String? = nil, path: String? = nil) {
    let file = path.flatMap(ServerMirrorPages.serverPath)
    guard copy != nil || file != nil else { return }
    let secret = openPassword
    run(String(localized: "Couldn’t Open the Backup")) {
      let preview = try await pages.openBackup(path: file, copy: copy, password: secret)
      openPassword = ""
      restoring = OpenedBackup(preview: preview)
    }
  }

  private func detect() {
    guard let folder = ServerMirrorPages.serverPath(clientFolder) else { return }
    run(String(localized: "Couldn’t Look There")) {
      if let found = try await pages.detectClient(in: folder) {
        client = found
      } else {
        notice = PageNotice(title: String(localized: "No List Found"), message: String(localized: "None of the apps that Swirl moves in from keeps its list in this folder."))
      }
    }
  }

  private func scan() {
    guard let folder = ServerMirrorPages.serverPath(clientFolder) else { return }
    let client = self.client
    run(String(localized: "Couldn’t Read the List")) { moving = ScannedList(scan: try await pages.scan(client, in: folder)) }
  }

  private func export() {
    guard let folder = ServerMirrorPages.serverPath(exportFolder) else { return }
    run(String(localized: "Couldn’t Export")) {
      let made = try await pages.export(to: folder)
      var lines = [String(localized: "Torrent files: \(made.torrentFiles)"), String(localized: "Magnet links: \(made.linksOnly)")]
      lines += made.problems.prefix(10)
      notice = PageNotice(title: String(localized: "Exported on “\(pages.name)”"), message: lines.joined(separator: "\n"))
    }
  }

  private func check() {
    run(String(localized: "Couldn’t Check the Library")) { isHealthy = try await pages.libraryIsHealthy() }
  }

  private func repair() {
    // An empty field names none, and the repair uses only what the server keeps itself (ServerMirrorPages.repairArguments).
    let folders = [repairFolder]
    run(String(localized: "Couldn’t Repair the Library")) {
      let made = try await pages.repair(torrentFolders: folders, dataFolders: [])
      isHealthy = nil
      repairFolder = ""
      var lines = [
        String(localized: "From the list: \(made.fromLibrary)"), String(localized: "From automatic copies: \(made.fromBackups)"),
        String(localized: "From torrent files: \(made.fromTorrentFiles)"), String(localized: "Lost: \(made.lost)"),
      ]
      lines += made.details.problems.prefix(10)
      notice = PageNotice(title: String(localized: "Repaired on “\(pages.name)”"), message: lines.joined(separator: "\n"))
    }
  }

  // MARK: Words

  /// What's under way there, in the words this device uses for its own.
  static func title(of kind: String) -> String {
    switch kind {
    case "backup": String(localized: "Backing Up")
    case "automatic": String(localized: "Making an Automatic Backup")
    case "opening": String(localized: "Opening the Backup")
    case "restore": String(localized: "Restoring")
    case "scan": String(localized: "Reading the Other App’s List")
    case "importing": String(localized: "Moving In")
    case "export": String(localized: "Exporting")
    case "repair": String(localized: "Repairing the Library")
    default: String(localized: "Working…")
    }
  }

  static func describe(_ work: RemoteStates.Backups.Work) -> String? {
    let stage: String? =
      switch work.stage ?? "" {
      case "preparing": String(localized: "Getting ready")
      case "writing": String(localized: "Writing")
      case "reading": String(localized: "Reading")
      case "checking": String(localized: "Checking files")
      case "adding": String(localized: "Adding transfers")
      case "exporting": String(localized: "Writing torrent files")
      case "repairing": String(localized: "Repairing")
      default: nil
      }
    let counted = work.total > 0 ? "\(work.done.formatted()) / \(work.total.formatted())" : nil
    let parts = [[stage, counted].compactMap { $0 }.joined(separator: " "), work.item ?? ""].filter { !$0.isEmpty }
    return parts.isEmpty ? nil : parts.joined(separator: " · ")
  }

  /// What a restore, an import or a repair did with transfers.
  static func words(_ report: RemoteStates.TransferReport) -> [String] {
    var lines = [String(localized: "Added: \(report.added)")]
    if report.replaced > 0 { lines.append(String(localized: "Replaced: \(report.replaced)")) }
    if report.alreadyHere > 0 { lines.append(String(localized: "Already there: \(report.alreadyHere)")) }
    if report.checking > 0 { lines.append(String(localized: "Being checked: \(report.checking)")) }
    if report.withoutFiles > 0 { lines.append(String(localized: "Without their files: \(report.withoutFiles)")) }
    return lines + report.problems.prefix(10)
  }
}

/// What a backup on the server holds, what of it comes back, and where its folders are on the server. Restoring replaces the
/// server's settings, categories, feeds and rules, so the sheet says so before anything changes, and asks once more.
private struct ServerRestoreSheet: View {
  let mirror: ServerMirror
  let preview: RemoteStates.BackupPreview
  let done: (PageNotice) -> Void
  @Environment(\.dismiss) private var dismiss
  @State private var choice = ServerMirrorPages.RestoreChoice()
  @State private var targets: [String: String] = [:]
  @State private var confirms = false
  @State private var isRestoring = false
  @State private var restored = false
  @State private var problem: String?

  private var pages: ServerMirrorPages { mirror.pages }

  var body: some View {
    let known = pages.knownFolders
    ServerSheet(title: String(localized: "Restore on “\(pages.name)”")) {
      Section {
        if let created = preview.created { LabeledContent("Made", value: created.formatted(date: .abbreviated, time: .shortened)) }
        let origin = [preview.system, preview.appVersion].filter { !$0.isEmpty }.joined(separator: " · ")
        if !origin.isEmpty { LabeledContent("On", value: origin) }
        LabeledContent("Transfers", value: preview.transfers.count.formatted())
        if preview.isEncrypted { Label("Encrypted", systemImage: "lock.fill") }
      }
      Section {
        Toggle("Transfers", isOn: $choice.transfers)
        Toggle("Settings and categories", isOn: $choice.settings)
          .disabled(!preview.hasSettings)
        Toggle("Feeds and rules", isOn: $choice.feeds)
          .disabled(preview.feedCount + preview.ruleCount == 0)
        if preview.connections > 0 { Toggle("Cloud connections", isOn: $choice.connections) }
        Toggle("Replace transfers that are there already", isOn: $choice.replacesExisting)
          .disabled(!choice.transfers)
        Toggle("Check every piece", isOn: $choice.checksEverything)
          .disabled(!choice.transfers)
      } header: {
        Text("What Comes Back")
      }
      if choice.transfers, !preview.folders.isEmpty {
        Section {
          ForEach(Array(preview.folders.prefix(50)), id: \.self) { folder in
            ServerFolderField(verbatim: folder, path: target(folder), known: known)
          }
          ServerFolderField(title: "Everything else", path: $choice.fallbackFolder, known: known, prompt: mirror.settings.downloadFolderPath)
        } header: {
          Text("Folders on the Server")
        } footer: {
          Text("Where the backup’s folders are on the server. What has no place there, or would be outside the folders it lets other devices name, goes to the folder for everything else.")
            .foregroundStyle(.secondary)
        }
      }
      Section {
        Label(warning, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
        if let problem { ProblemLabel(text: problem) }
      }
    } actions: {
      Button("Restore…", role: .destructive) { confirms = true }
        .disabled(isRestoring || !pages.may("backup.restore") || !(choice.transfers || choice.settings || choice.feeds || choice.connections))
    }
    .confirmationDialog(String(localized: "Restore on “\(pages.name)”?"), isPresented: $confirms, titleVisibility: .visible) {
      Button("Restore", role: .destructive, action: restore)
    } message: {
      Text(warning)
    }
    .onAppear {
      for pair in preview.suggestions where targets[pair.from] == nil { targets[pair.from] = pair.to }
    }
    .onDisappear {
      // What the server read stays there until it's restored or let go of.
      if !restored { pages.closeBackup(preview.token) }
    }
  }

  private var warning: String {
    if (choice.settings && preview.hasSettings) || (choice.feeds && preview.feedCount + preview.ruleCount > 0) {
      return String(
        localized: "The settings, categories, feeds and rules of “\(pages.name)” are replaced with those in the backup, and it takes them when it starts again. Its transfers stay, unless you replace them.")
    }
    return String(localized: "The backup’s transfers are added to those of “\(pages.name)”. Its transfers stay, unless you replace them.")
  }

  private func target(_ folder: String) -> Binding<String> {
    Binding { targets[folder] ?? "" } set: { targets[folder] = $0 }
  }

  private func restore() {
    var chosen = choice
    chosen.folders = preview.folders.map { RemoteStates.FolderPair(from: $0, to: ServerMirrorPages.serverPath(targets[$0] ?? "") ?? "") }
    chosen.fallbackFolder = ServerMirrorPages.serverPath(choice.fallbackFolder) ?? ""
    isRestoring = true
    problem = nil
    Task {
      defer { isRestoring = false }
      do {
        let summary = try await pages.restore(token: preview.token, chosen)
        restored = true
        var lines = summary.transfers.map(ServerBackupPage.words) ?? []
        if summary.connections > 0 { lines.append(String(localized: "Cloud connections: \(summary.connections)")) }
        if summary.needsRestart { lines.append(String(localized: "“\(pages.name)” takes the restored settings and feeds when it starts again.")) }
        done(PageNotice(title: String(localized: "Restored on “\(pages.name)”"), message: lines.joined(separator: "\n")))
        dismiss()
      } catch {
        problem = error.localizedDescription
      }
    }
  }
}

/// Another app's list on the server, where its folders are there, and how its transfers come in.
private struct ServerMoveInSheet: View {
  let mirror: ServerMirror
  let scan: RemoteStates.ImportScan
  let done: (PageNotice) -> Void
  @Environment(\.dismiss) private var dismiss
  @State private var choice = ServerMirrorPages.ImportChoice()
  @State private var targets: [String: String] = [:]
  @State private var makesCategories = true
  @State private var items: [RemoteStates.ImportItem]?
  @State private var isWorking = false
  @State private var finished = false
  @State private var problem: String?

  private var pages: ServerMirrorPages { mirror.pages }
  private var clientName: String { TorrentClient(rawValue: scan.client)?.name ?? scan.client }

  var body: some View {
    let known = pages.knownFolders
    ServerSheet(title: String(localized: "Move In on “\(pages.name)”")) {
      Section {
        LabeledContent("App", value: clientName)
        LabeledContent("Transfers", value: scan.transfers.count.formatted())
        ForEach(Array(scan.problems.prefix(20)), id: \.self) { ProblemLabel(text: $0, isWarning: true) }
      }
      if !scan.folders.isEmpty {
        Section {
          ForEach(Array(scan.folders.prefix(50)), id: \.self) { folder in
            ServerFolderField(verbatim: folder, path: target(folder), known: known)
          }
          ServerFolderField(title: "Everything else", path: $choice.fallbackFolder, known: known, prompt: mirror.settings.downloadFolderPath)
        } header: {
          Text("Folders on the Server")
        } footer: {
          Text("Where the files of \(clientName)’s transfers are on the server. What has no place there, or would be outside the folders it lets other devices name, goes to the folder for everything else.")
            .foregroundStyle(.secondary)
        }
      }
      if !scan.categories.isEmpty {
        Section {
          Toggle("Make categories of its categories", isOn: $makesCategories)
          Toggle("Its categories also become labels", isOn: $choice.categoriesBecomeLabels)
        } header: {
          Text("Categories")
        }
      }
      Section {
        Toggle("Keep whether each one was paused", isOn: $choice.keepsStates)
        Toggle("Check every piece", isOn: $choice.checksEverything)
      }
      Section {
        if let items {
          ForEach(Array(items.prefix(200))) { item in
            VStack(alignment: .leading, spacing: 2) {
              Text(item.name).lineLimit(1).truncationMode(.middle)
              Text(Self.state(of: item)).font(.caption).foregroundStyle(item.filesFound ? Color.secondary : Color.orange)
            }
            .accessibilityElement(children: .combine)
          }
          if items.count > 200 { Text("And \(items.count - 200) more").foregroundStyle(.secondary) }
        } else {
          Button("Preview") { preview() }
            .disabled(isWorking || !pages.may("import.preview"))
        }
      } header: {
        Text("What Comes In")
      }
      if let problem { Section { ProblemLabel(text: problem) } }
    } actions: {
      Button("Move In") { run() }
        .disabled(isWorking || !pages.may("import.run"))
    }
    .onAppear {
      for pair in scan.suggestions where targets[pair.from] == nil { targets[pair.from] = pair.to }
    }
    .onDisappear {
      if !finished { pages.closeImport(scan.token) }
    }
  }

  private func target(_ folder: String) -> Binding<String> {
    Binding { targets[folder] ?? "" } set: { targets[folder] = $0 }
  }

  /// The choices as the server takes them.
  private var chosen: ServerMirrorPages.ImportChoice {
    var chosen = choice
    chosen.folders = scan.folders.map { RemoteStates.FolderPair(from: $0, to: ServerMirrorPages.serverPath(targets[$0] ?? "") ?? "") }
    chosen.fallbackFolder = ServerMirrorPages.serverPath(choice.fallbackFolder) ?? ""
    return chosen
  }

  private static func state(of item: RemoteStates.ImportItem) -> String {
    var parts = [item.folder]
    if item.isAlreadyHere { parts.append(String(localized: "Already there")) }
    if !item.filesFound { parts.append(String(localized: "Files not found")) }
    return (parts + item.notes.prefix(3)).filter { !$0.isEmpty }.joined(separator: " · ")
  }

  private func preview() {
    isWorking = true
    problem = nil
    let chosen = self.chosen
    Task {
      defer { isWorking = false }
      do { items = try await pages.previewImport(token: scan.token, chosen) } catch { problem = error.localizedDescription }
    }
  }

  private func run() {
    isWorking = true
    problem = nil
    let wanted = self.chosen
    let names = makesCategories ? scan.categories.map(\.name) : []
    Task {
      defer { isWorking = false }
      do {
        var chosen = wanted
        // Its categories become the server's own, by name, just before the transfers come in.
        if !names.isEmpty { chosen.categories = try await pages.makeCategories(names) }
        let report = try await pages.runImport(token: scan.token, chosen)
        finished = true
        done(PageNotice(title: String(localized: "Moved In on “\(pages.name)”"), message: ServerBackupPage.words(report).joined(separator: "\n")))
        dismiss()
      } catch {
        problem = error.localizedDescription
      }
    }
  }
}
