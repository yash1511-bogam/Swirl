import DownloadKit
import SwiftUI
import UniformTypeIdentifiers

/// A file from the web in Downloads, beside videos and songs: its progress, speed, connections and mirrors, what it was
/// checked with, warnings, why it waits, and what can be done with it.
struct WebDownloadRow: View {
  @Environment(WebDownloadStore.self) private var web
  @State private var isHovered = false
  @State private var isRemoving = false
  @State private var isShowingDetails = false
  @State private var isSigningIn = false
  @State private var isReplacingLink = false
  @State private var problem: String?
  /// macOS checks a program in it before it first runs.
  @State private var isQuarantined = false
  let download: WebDownload

  var body: some View {
    HStack(spacing: 14) {
      FileTypeIcon(name: download.name, file: download.fileURL, width: 88)
      VStack(alignment: .leading, spacing: 5) {
        Text(download.name)
          .fontWeight(.medium)
          .lineLimit(1)
          .truncationMode(.middle)
        if download.isActive || download.state == .paused {
          ProgressBar(value: progress, tint: download.state == .paused ? .secondary : download.state == .checking ? .checking : .download, height: 4)
        }
        Text(WebDownloadStatus.describe(download))
          .font(.callout)
          .foregroundStyle(download.state == .failed ? AnyShapeStyle(.red) : AnyShapeStyle(.secondary))
          .monospacedDigit()
          .lineLimit(download.state == .failed ? 2 : 1)
        WebDownloadNotes(download: download, isQuarantined: isQuarantined)
      }
      .accessibilityElement(children: .combine)
      Spacer(minLength: 0)
      HStack(spacing: 4) { buttons }
        .buttonStyle(.borderless)
        .buttonBorderShape(.circle)
        .labelStyle(.iconOnly)
        .imageScale(.large)
    }
    .padding(10)
    .background(.quaternary.opacity(isHovered ? 0.5 : 0), in: .rect(cornerRadius: 14))
    .contentShape(.rect)
    .onHover { isHovered = $0 }
    .onTapGesture(count: 2, perform: open)
    .contextMenu { menu }
    .task(id: download.fileURL) { isQuarantined = await Self.isQuarantinedProgram(download.fileURL) }
    .confirmationDialog("Remove “\(download.name)”?", isPresented: $isRemoving) {
      Button("Remove from List") { remove(deletingFile: false) }
      Button("Remove and Delete File", role: .destructive) { remove(deletingFile: true) }
      Button("Cancel", role: .cancel) {}
    } message: {
      Text(download.note.cloud == nil ? "Deleting the file can’t be undone." : "The file is deleted from your cloud storage, which you can’t undo.")
    }
    .alert("Couldn’t Delete Everything", isPresented: Binding(get: { problem != nil }, set: { if !$0 { problem = nil } })) {
      Button("OK") {}
    } message: {
      Text(problem ?? "")
    }
    .appSheet(isPresented: $isShowingDetails) { WebDownloadDetails(id: download.id) }
    .appSheet(isPresented: $isSigningIn) { WebSignInSheet(download: download) }
    .appSheet(isPresented: $isReplacingLink) { ReplaceLinkSheet(download: download) }
  }

  private var progress: Double {
    download.state == .checking ? download.status.checked ?? 0 : download.status.progress ?? 0
  }

  @ViewBuilder private var buttons: some View {
    switch download.state {
    case .done:
      if download.fileURL != nil {
        Button("Open", systemImage: "arrow.up.forward.circle.fill", action: open)
          .foregroundStyle(.tint)
          .help("Open")
      }
      revealButton("folder.circle").help(download.note.cloud == nil ? "Show in Finder" : "Show in Cloud Storage")
    // One that waits while everything is held back goes on afterwards, unless it's paused.
    case _ where download.canPause || download.note.isHeld:
      Button("Pause", systemImage: "pause.circle") { web.pause(download.id) }.help("Pause")
    case .paused, .failed:
      if download.asksForSignIn {
        Button("Sign In", systemImage: "person.badge.key") { isSigningIn = true }.help("Sign In")
      } else {
        resumeButton.help(download.state == .failed ? "Try Again" : "Resume")
      }
    default:
      EmptyView()
    }
    Button("Details", systemImage: "info.circle") { isShowingDetails = true }.help("Details")
    Button("Remove from List", systemImage: "xmark.circle", action: askToRemove).help("Remove from List")
  }

  @ViewBuilder private var menu: some View {
    if download.state == .done {
      if let file = download.fileURL {
        Button("Open", systemImage: "arrow.up.forward.app", action: open)
        OpenWithMenu(file: file) { web.open(id: download.id, with: $0) }
      }
      revealButton("folder")
    }
    if download.canPause || download.note.isHeld { Button("Pause", systemImage: "pause") { web.pause(download.id) } }
    if download.canResume, !download.note.isHeld { resumeButton }
    if download.state != .queued, download.state != .done {
      Button("Start Over", systemImage: "arrow.counterclockwise") { web.startOver(download.id) }
    }
    if download.asksForSignIn || download.note.hasSignIn {
      Button("Sign In…", systemImage: "person.badge.key") { isSigningIn = true }
    }
    // A new address for the same file, such as after the link expired.
    if download.state != .done, download.state != .checking {
      Button("Replace Link…", systemImage: "link.badge.plus") { isReplacingLink = true }
    }
    // Their order in the queue decides which go first.
    if download.state != .done {
      Button("Move to Top", systemImage: "arrow.up.to.line") { web.move(download.id, to: 0) }
      Button("Move to Bottom", systemImage: "arrow.down.to.line") { web.move(download.id, to: Int.max) }
    }
    Button("Details", systemImage: "info.circle") { isShowingDetails = true }
    Divider()
    Button("Copy Link", systemImage: "link") {
      NSPasteboard.general.clearContents()
      NSPasteboard.general.setString(download.status.url.absoluteString, forType: .string)
    }
    if ["http", "https"].contains(download.status.url.scheme?.lowercased() ?? "") {
      Button("Open in Browser", systemImage: "safari") { NSWorkspace.shared.open(download.status.url) }
    }
    Divider()
    Button("Remove from List", systemImage: "xmark", role: .destructive) { remove(deletingFile: false) }
    if hasFile {
      Button("Remove and Delete File…", systemImage: "trash", role: .destructive) { isRemoving = true }
    }
  }

  private var resumeButton: some View {
    Button(download.state == .failed ? "Try Again" : "Resume", systemImage: download.state == .failed ? "arrow.clockwise.circle" : "arrow.down.circle") {
      if download.state == .failed { web.retry(download.id) } else { web.resume(download.id) }
    }
  }

  private func revealButton(_ symbol: String) -> some View {
    Button(
      download.note.cloud == nil ? "Show in Finder" : "Show in Cloud Storage", systemImage: download.note.cloud == nil ? symbol : "externaldrive.badge.icloud"
    ) {
      web.reveal(id: download.id)
    }
  }

  /// A finished file, here, in the cloud or on a server, which removing can keep.
  private var hasFile: Bool { download.hasFinishedFile }

  /// What's finished is asked about first, since its file can stay. An unfinished one goes with what arrived of it.
  private func askToRemove() {
    if hasFile { isRemoving = true } else { remove(deletingFile: false) }
  }

  private func remove(deletingFile: Bool) {
    let id = download.id
    Task { do { try await web.remove(id, deletingFile: deletingFile) } catch { problem = error.localizedDescription } }
  }

  private func open() {
    if download.state == .done { web.open(id: download.id) } else { isShowingDetails = true }
  }

  /// Whether a finished file is marked as downloaded from the internet and is something that can run, or hold what runs.
  private static func isQuarantinedProgram(_ file: URL?) async -> Bool {
    guard let file else { return false }
    return await Task.detached(priority: .utility) {
      guard (try? file.resourceValues(forKeys: [.quarantinePropertiesKey]))?.quarantineProperties != nil else { return false }
      let type = (try? file.resourceValues(forKeys: [.contentTypeKey]))?.contentType ?? UTType(filenameExtension: file.pathExtension)
      let kinds: [UTType] = [.application, .executable, .diskImage, .archive] + [UTType("com.apple.installer-package-archive")].compactMap(\.self)
      return kinds.contains { type?.conforms(to: $0) == true }
    }.value
  }
}

/// What a web download's card says below its progress: why it waits, what it was checked with, its warnings, and what its
/// category did.
struct WebDownloadNotes: View {
  let download: WebDownload
  var isQuarantined = false

  var body: some View {
    let status = download.status
    VStack(alignment: .leading, spacing: 3) {
      if status.state != .failed, let reason = download.reason {
        note(reason, "clock")
      }
      if let line = download.checkLine {
        note(line, status.check.result == .matched ? "checkmark.seal.fill" : "questionmark.diamond", tint: status.check.result == .matched ? .checking : .secondary)
      }
      ForEach(download.warningMessages, id: \.self) { note($0, "exclamationmark.triangle.fill", isWarning: true) }
      if isQuarantined {
        note(String(localized: "Marked as downloaded from the internet, so macOS checks it before it first opens."), "checkmark.shield")
      }
      ForEach(download.note.problems, id: \.self) { note($0, "exclamationmark.triangle.fill", isWarning: true) }
      ForEach(download.note.results, id: \.self) { note($0, "checkmark.circle") }
    }
    .font(.callout)
  }

  private func note(_ text: String, _ symbol: String, tint: Color = .secondary, isWarning: Bool = false) -> some View {
    Label {
      Text(text).foregroundStyle(isWarning ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary)).fixedSize(horizontal: false, vertical: true)
    } icon: {
      Image(systemName: symbol).foregroundStyle(isWarning ? .orange : tint)
    }
    .lineLimit(3)
  }
}

/// A file's icon on the same tile as the pictures of videos, so that both kinds line up in one list.
struct FileTypeIcon: View {
  let name: String
  var file: URL?
  let width: CGFloat

  var body: some View {
    ZStack {
      Rectangle().fill(.quaternary)
      Image(nsImage: icon)
        .resizable()
        .scaledToFit()
        .frame(width: width * 0.4, height: width * 0.4)
    }
    .frame(width: width, height: (width * 9 / 16).rounded())
    .clipShape(.rect(cornerRadius: 6))
    .accessibilityHidden(true)
  }

  private var icon: NSImage {
    if let file, FileManager.default.fileExists(atPath: file.path) { return NSWorkspace.shared.icon(forFile: file.path) }
    return NSWorkspace.shared.icon(for: UTType(filenameExtension: (name as NSString).pathExtension) ?? .data)
  }
}

/// A page whose linked files wait to be chosen by kind, after it was opened, pasted or shared somewhere else in Swirl.
struct PageOfferCard: View {
  @Environment(WebDownloadStore.self) private var web
  let offer: PageOffer
  @State private var kinds: Set<ContentKind> = []
  @State private var problem: String?
  @State private var isAdding = false

  var body: some View {
    let chosen = offer.links.links(of: kinds)
    VStack(alignment: .leading, spacing: 16) {
      HStack(spacing: 12) {
        Image(systemName: LinkFacts.Kind.page.symbol)
          .font(.title3)
          .foregroundStyle(.tint)
          .frame(width: 28)
          .accessibilityHidden(true)
        VStack(alignment: .leading, spacing: 2) {
          Text(LinkFacts.Kind.page.title).fontWeight(.medium)
          Text(offer.page.host(percentEncoded: false) ?? offer.page.absoluteString)
            .font(.callout)
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .truncationMode(.middle)
        }
        .accessibilityElement(children: .combine)
        Spacer()
        Button("Dismiss", systemImage: "xmark.circle.fill") { web.dismissOffer() }
          .labelStyle(.iconOnly)
          .buttonStyle(.plain)
          .foregroundStyle(.secondary)
          .imageScale(.large)
          .help("Dismiss")
      }
      PageKindChips(page: offer.links, selection: $kinds)
      if !chosen.isEmpty { LinksPreview(preview: WebLinkCard.preview(chosen.map(\.name)), count: chosen.count) }
      if let problem { ProblemLabel(text: problem) }
      HStack(spacing: 10) {
        Button("Look for Video or Audio") { web.offerToMedia() }
          .buttonStyle(.bordered)
          .buttonBorderShape(.capsule)
          .controlSize(.large)
        Spacer(minLength: 12)
        Button {
          isAdding = true
          Task {
            do { try await web.takeOffer(kinds: kinds) } catch { problem = error.localizedDescription }
            isAdding = false
          }
        } label: {
          Label("Download", systemImage: "arrow.down").padding(.horizontal, 6)
        }
        .buttonStyle(.borderedProminent)
        .buttonBorderShape(.capsule)
        .controlSize(.large)
        .disabled(chosen.isEmpty || isAdding)
      }
    }
    .padding(18)
    .card(cornerRadius: 20, darkOpacity: 0.4)
  }
}

/// A name and password, cookies or headers for a download that's in the list already. One that waited for them goes on.
struct WebSignInSheet: View {
  @Environment(WebDownloadStore.self) private var web
  @Environment(\.dismiss) private var dismiss
  let download: WebDownload
  @State private var user = ""
  @State private var password = ""
  @State private var cookies = ""
  @State private var headers = ""

  var body: some View {
    NavigationStack {
      Form {
        Section {
          TextField("User Name", text: $user).textContentType(.username)
          SecureField("Password", text: $password).textContentType(.password)
        } header: {
          if let message = download.asksForSignIn ? download.status.message : nil { Text(message) }
        }
        Section {
          TextField("Cookies", text: $cookies, prompt: Text("Cookies, as your browser sends them"), axis: .vertical).lineLimit(2...4)
          TextField("Headers", text: $headers, prompt: Text("Headers, one per line: “Name: value”"), axis: .vertical)
            .lineLimit(2...5)
            .font(.body.monospaced())
        } footer: {
          Text("Kept only in Swirl’s encrypted store, and sent only to \(download.status.url.host(percentEncoded: false) ?? "").")
            .foregroundStyle(.secondary)
        }
        if download.note.hasSignIn {
          Section {
            Button("Remove Sign-In", role: .destructive) {
              web.setSignIn(nil, for: download.id)
              dismiss()
            }
          }
        }
      }
      .formStyle(.grouped)
      .sheetTitle("Sign In")
      .toolbar {
        ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
        ToolbarItem(placement: .confirmationAction) {
          Button("Save") {
            web.setSignIn(DownloadSignIn.typed(user: user, password: password, cookies: cookies, headers: headers), for: download.id)
            dismiss()
          }
          .disabled(DownloadSignIn.typed(user: user, password: password, cookies: cookies, headers: headers) == nil)
        }
      }
    }
    .frame(width: 460, height: 420)
  }
}
