import SwiftUI
import TorrentEngine
import UniformTypeIdentifiers

/// Back Up Now: everything in one file, with a password if the person wants one, and then into Files or anywhere the
/// share sheet goes. The file waits in the temporary folder until then, and goes once the sheet closes.
struct BackUpSheet: View {
  @Environment(BackupStore.self) private var backups
  @Environment(\.dismiss) private var dismiss
  @State private var usesPassword = false
  @State private var password = ""
  @State private var repeated = ""
  @State private var made: BackupSummary?
  @State private var isSaving = false
  @State private var isSaved = false
  @State private var problem: String?
  @State private var task: Task<Void, Never>?

  private var isWorking: Bool { backups.work?.kind == .backup }
  private var passwordsDiffer: Bool { usesPassword && password != repeated && !repeated.isEmpty }
  private var canBackUp: Bool { !isWorking && (!usesPassword || (!password.isEmpty && password == repeated)) }

  var body: some View {
    NavigationStack {
      Form {
        Group {
          Section {
            contents("arrow.up.arrow.down", "Transfers, with how far they got", isIn: true)
            contents("gearshape", "Settings, categories and their rules", isIn: true)
            contents("dot.radiowaves.up.forward", "Feeds and their rules", isIn: true)
            contents("key", "Cloud connections, feed logins and the proxy’s password", isIn: usesPassword)
          } header: {
            Text("In the Backup")
          }
          Section {
            Toggle("Protect with a password", isOn: $usesPassword.animation(Motion.considerate(Motion.regular)))
            if usesPassword {
              SecureField("Password", text: $password).textContentType(.newPassword)
              SecureField("Repeat Password", text: $repeated).textContentType(.newPassword)
            }
          } footer: {
            if passwordsDiffer {
              Text("The two passwords aren’t the same.").foregroundStyle(.orange)
            } else if usesPassword {
              Text("Everything in it is encrypted with the password. Keep it somewhere safe: without it, nobody can open the backup, Swirl included.")
            } else {
              Text("Without a password, cloud connections, feed logins and the proxy’s password stay out, and anyone with the file can read the rest.")
            }
          }
          .disabled(isWorking || made != nil)
          if let made { done(made) }
          if let problem { Section { NoticeLabel(text: problem) } }
        }
        .listRowBackground(Color.cardFill)
      }
      .canvasForm()
      .navigationTitle("Back Up Now")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          if made == nil {
            Button("Cancel", systemImage: "xmark") { cancel() }
          } else {
            Button("Done", systemImage: "checkmark") { dismiss() }
          }
        }
      }
      .barsOnTop()
      .safeAreaInset(edge: .bottom) { bottom }
      .fileMover(isPresented: $isSaving, file: made?.url) { result in
        switch result {
        case .success:
          isSaved = true
          Haptics.play(.success)
        case .failure(let error):
          if (error as? CocoaError)?.code != .userCancelled { problem = error.localizedDescription }
        }
      }
    }
    .interactiveDismissDisabled(isWorking)
    .onDisappear(perform: tidy)
  }

  @ViewBuilder private var bottom: some View {
    if isWorking {
      BackupWorkCard()
    } else if let made, !isSaved {
      VStack(spacing: 0) {
        BigButton(title: "Save to Files…", symbol: "folder") { isSaving = true }
        Button("Share…", systemImage: "square.and.arrow.up") { ShareSheet.present([made.url]) }
          .font(.subheadline.weight(.semibold))
          .frame(minHeight: Metrics.touch)
          .padding(.bottom, 8)
          .frame(maxWidth: .infinity)
          .background { BarBackdrop() }
      }
    } else if made == nil {
      BigButton(title: "Back Up", symbol: "externaldrive.badge.plus", action: backUp).disabled(!canBackUp)
    }
  }

  private func contents(_ symbol: String, _ title: LocalizedStringKey, isIn: Bool) -> some View {
    Label {
      Text(title).foregroundStyle(isIn ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
    } icon: {
      Image(systemName: isIn ? symbol : "minus.circle").foregroundStyle(isIn ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
    }
    .accessibilityValue(isIn ? Text("Included") : Text("Left out"))
  }

  private func done(_ made: BackupSummary) -> some View {
    Section {
      LabeledContent("Transfers", value: made.transfers.formatted())
      LabeledContent("Size", value: Format.bytes(made.bytes))
      LabeledContent("Encrypted", value: made.isEncrypted ? String(localized: "Yes") : String(localized: "No"))
      if isSaved { Label("Saved", systemImage: "checkmark.circle.fill").foregroundStyle(.green) }
    } header: {
      Text("Ready")
    } footer: {
      Text("Keep it somewhere other than this device, such as iCloud Drive, another computer or a drive.")
    }
  }

  private func backUp() {
    let url = backups.temporaryURL(), secret = usesPassword ? password : nil
    problem = nil
    task = Task {
      do {
        let summary = try await backups.backUp(to: url, password: secret)
        // The file has it now; the typed words don't stay.
        password = ""
        repeated = ""
        Motion.run { made = summary }
        Haptics.play(.success)
      } catch is CancellationError {
      } catch {
        if case BackupError.cancelled? = error as? BackupError { return }
        problem = error.localizedDescription
        Haptics.play(.failure)
      }
    }
  }

  private func cancel() {
    if isWorking { backups.cancel() }
    task?.cancel()
    dismiss()
  }

  /// A file that wasn't saved anywhere doesn't stay in the temporary folder.
  private func tidy() {
    task?.cancel()
    guard let made, !isSaved else { return }
    try? FileManager.default.removeItem(at: made.url)
  }
}

/// What's under way, at the bottom of a sheet where its button was.
struct BackupWorkCard: View {
  @Environment(BackupStore.self) private var backups

  var body: some View {
    Group {
      if let work = backups.work { BackupWorkRow(work: work) }
    }
    .padding(16)
    .card(radius: 24)
    .frame(maxWidth: Metrics.readable)
    .padding(.horizontal, Metrics.margin)
    .padding(.bottom, 8)
  }
}

/// Repair Library: rebuilds a damaged list of transfers from what's left of it, the newest automatic copies, and torrent
/// files in folders the person chooses, whose downloaded files are looked for in other folders they choose.
struct RepairSheet: View {
  @Environment(BackupStore.self) private var backups
  @Environment(\.dismiss) private var dismiss
  @State private var torrentFolders: [URL] = []
  @State private var dataFolders: [URL] = []
  @State private var picksTorrentFolders = false
  @State private var picksDataFolders = false
  @State private var isConfirming = false
  @State private var report: RepairReport?
  @State private var problem: String?

  private var isWorking: Bool { backups.work?.kind == .repair }

  var body: some View {
    NavigationStack {
      Form {
        Group {
          if let report {
            result(report)
          } else {
            Section {
              Label {
                Text("Only for a list of transfers that’s damaged. Swirl puts the library’s file aside and makes a new one from what can still be read of it, the newest automatic backups and the torrent files in the folders below. A transfer that’s in none of them is lost. Downloaded files are never deleted.")
              } icon: {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
              }
            }
            folders(
              "Torrent Files", $torrentFolders, isPicking: $picksTorrentFolders, keepsAccess: false,
              footer: "Folders with torrent files, looked into two folders deep.")
            folders(
              "Downloaded Files", $dataFolders, isPicking: $picksDataFolders, keepsAccess: true,
              footer: "Where the transfers’ files are. The downloads folder is looked into as well.")
          }
          if let problem { Section { NoticeLabel(text: problem) } }
        }
        .listRowBackground(Color.cardFill)
      }
      .canvasForm()
      .navigationTitle("Repair Library")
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
          BigButton(title: "Repair Library", symbol: "wrench.and.screwdriver") { isConfirming = true }.disabled(backups.work != nil)
        }
      }
      .alert("Repair the Library?", isPresented: $isConfirming) {
        Button("Repair", role: .destructive, action: repair)
        Button("Cancel", role: .cancel) {}
      } message: {
        Text("Transfers that can’t be found in the library, the automatic backups or the torrent files are lost. Their downloaded files stay where they are.")
      }
      .onChange(of: isConfirming) { _, isAsked in if isAsked { Haptics.play(.warning) } }
    }
    .interactiveDismissDisabled(isWorking)
  }

  /// - Parameter keepsAccess: For folders the transfers' files stay in, which Swirl needs after a restart too. Others are only
  ///   opened while the repair reads them.
  private func folders(_ title: LocalizedStringKey, _ list: Binding<[URL]>, isPicking: Binding<Bool>, keepsAccess: Bool, footer: LocalizedStringKey) -> some View {
    Section {
      ForEach(list.wrappedValue, id: \.self) { url in Label(FilesApp.name(of: url), systemImage: "folder") }
        .onDelete { list.wrappedValue.remove(atOffsets: $0) }
      Button("Add Folder…", systemImage: "folder.badge.plus") { isPicking.wrappedValue = true }
        .fileImporter(isPresented: isPicking, allowedContentTypes: [.folder], allowsMultipleSelection: true) { result in
          guard case .success(let urls) = result else { return }
          for url in urls where !list.wrappedValue.contains(url) {
            if keepsAccess { FolderAccess.remember(url) }
            list.wrappedValue.append(url)
          }
        }
    } header: {
      Text(title)
    } footer: {
      Text(footer)
    }
  }

  private func result(_ report: RepairReport) -> some View {
    Group {
      Section {
        if report.wasDamaged {
          Label("The library was damaged. Swirl put it aside and made a new one.", systemImage: "checkmark.seal")
        } else {
          Label("The library could be read. Missing transfers were added to it.", systemImage: "checkmark.seal")
        }
        LabeledContent("From the library", value: report.fromLibrary.formatted())
        LabeledContent("From backups", value: report.fromBackups.formatted())
        LabeledContent("From torrent files", value: report.fromTorrentFiles.formatted())
        if report.lost > 0 { LabeledContent("Couldn’t be read", value: report.lost.formatted()) }
        if report.details.withoutFiles > 0 { LabeledContent("Without their files", value: report.details.withoutFiles.formatted()) }
      } header: {
        Text("Repaired")
      } footer: {
        if report.details.withoutFiles > 0 { Text("Transfers whose files weren’t found start again once you resume them.") }
      }
      ProblemList(problems: report.details.problems)
    }
  }

  private func repair() {
    problem = nil
    let torrents = torrentFolders, data = dataFolders
    Task {
      do {
        // The repair opens the folders for as long as it reads them.
        let made = try await backups.repair(torrentFolders: torrents, dataFolders: data)
        Motion.run { report = made }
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

/// What went wrong, transfer by transfer, as the engine said it. Long lists are cut short.
struct ProblemList: View {
  let problems: [String]

  var body: some View {
    if !problems.isEmpty {
      Section {
        ForEach(Array(problems.prefix(100).enumerated()), id: \.offset) { Text(verbatim: $0.element).font(.footnote) }
        if problems.count > 100 { Text("And \(problems.count - 100) more").font(.footnote).foregroundStyle(.secondary) }
      } header: {
        Text("Problems: \(problems.count)")
      }
    }
  }
}
