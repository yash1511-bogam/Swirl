import DownloadKit
import QuickLookThumbnailing
import SwiftUI

/// A file from the web among the videos and songs in Downloads. It's as tall as theirs, with one line of details that leaves
/// out what matters least; everything else is on its page (`WebDownloadPage`).
struct WebDownloadCard: View {
  @Environment(WebDownloadStore.self) private var web
  @Environment(Navigator.self) private var navigator
  let download: WebDownload
  @Binding var openRow: String?
  /// Every card has the same room for its title.
  let lines: Int
  @State private var isRemoving = false
  @State private var isShowingPage = false
  @State private var isSigningIn = false
  @State private var isReplacingLink = false
  @State private var problem: String?
  @Environment(\.dynamicTypeSize) private var typeSize

  var body: some View {
    SwipeRow(id: "web-" + download.id, openRow: $openRow, leading: leading, trailing: trailing) {
      Button(action: tap) {
        HStack(spacing: 12) {
          FileTile(name: download.name, file: download.fileURL, width: 100)
          VStack(alignment: .leading, spacing: 4) {
            Text(download.name.keepingUnits)
              .font(.subheadline.weight(.semibold))
              .lineLimit(lines, reservesSpace: true)
              .multilineTextAlignment(.leading)
            // Kept when a download is done, so that nothing jumps.
            ProgressBar(value: progress, tint: download.state == .paused ? .secondary : download.state == .checking ? .checking : .download, height: 5)
              .animation(Motion.isReduced ? nil : .smooth(duration: 0.6), value: progress)
              .opacity(download.isActive || download.state == .paused ? 1 : 0)
            details
          }
          .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, 12)
        .padding(.leading, 12)
        // The buttons lie over it, so that each can be touched by itself.
        .padding(.trailing, 8 + Metrics.touch + 8)
        .frame(minHeight: 2 * Metrics.touch + 12)
        .card(radius: 22)
      }
      .buttonStyle(.press)
      .overlay(alignment: .trailing) { buttons.padding(.trailing, 8) }
      .contextMenu { menu }
      .accessibilityElement(children: .combine)
      // All of it, also what there's no room for.
      .accessibilityLabel(([download.name] + WebDownloadCard.everything(download)).joined(separator: ", "))
      .accessibilityIdentifier("card")
    }
    .alert("Remove “\(download.name)”?", isPresented: $isRemoving) {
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
    .sheet(isPresented: $isShowingPage) { WebDownloadPage(id: download.id) }
    .sheet(isPresented: $isSigningIn) { WebSignInSheet(download: download) }
    .sheet(isPresented: $isReplacingLink) { ReplaceLinkSheet(download: download) }
  }

  private var progress: Double { download.state == .checking ? download.status.checked ?? 0 : download.status.progress ?? 0 }

  /// The status, and below the bar what's worth knowing first: a warning, why it waits, or what it was checked with.
  @ViewBuilder private var details: some View {
    if download.state == .failed {
      Text(verbatim: " ").font(.caption).frame(maxWidth: .infinity, alignment: .leading)
        .overlay(alignment: .topLeading) {
          Text(WebDownloadStatus.describe(download)).font(.caption).foregroundStyle(.red).lineLimit(2).minimumScaleFactor(0.8)
            .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true).offset(y: -6)
        }
    } else {
      HStack(spacing: 4) {
        if !download.warningMessages.isEmpty || !download.note.problems.isEmpty {
          Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange).accessibilityHidden(true)
        } else if download.status.check.result == .matched {
          Image(systemName: "checkmark.seal.fill").foregroundStyle(Color.checking).accessibilityHidden(true)
        }
        ViewThatFits(in: .horizontal) { ForEach(WebDownloadCard.choices(download), id: \.self) { Text($0.keepingUnits) } }
      }
      .font(.caption)
      .foregroundStyle(.secondary)
      .monospacedDigit()
      .lineLimit(1)
      .minimumScaleFactor(typeSize.isAccessibilitySize ? 0.6 : 1)
    }
  }

  /// One line, from all there is to the least: the status with why it waits or what it was checked with, then less of it.
  static func choices(_ download: WebDownload) -> [String] {
    let status = WebDownloadStatus.choices(download)
    var all: [String] = []
    if download.state == .queued || download.note.isHeld, let reason = download.reason { all.append(reason) }
    if download.state == .done, let check = download.checkLine { all += [status[0] + " · " + check, check] }
    return all + status
  }

  /// Everything the card would say with room enough, for VoiceOver.
  static func everything(_ download: WebDownload) -> [String] {
    var all = [WebDownloadStatus.describe(download)]
    if download.state != .failed, let reason = download.reason { all.append(reason) }
    if let check = download.checkLine { all.append(check) }
    all += download.warningMessages + download.note.problems
    return all
  }

  /// What's done most first, and its page below it.
  private var buttons: some View {
    VStack(spacing: 0) {
      switch download.state {
      case .done:
        round(download.note.cloud == nil ? "Show in Files" : "Show in Cloud Storage", download.note.cloud == nil ? "folder" : "externaldrive.badge.icloud", isMain: true) {
          web.reveal(id: download.id)
        }
      case _ where download.canPause || download.note.isHeld:
        round("Pause", "pause.fill", isMain: true) { web.pause(download.id) }
      case .paused:
        round("Resume", "arrow.down", isMain: true) { web.resume(download.id) }
      case .failed:
        if download.asksForSignIn {
          round("Sign In", "person.badge.key", isMain: true) { isSigningIn = true }
        } else {
          round("Try Again", "arrow.clockwise", isMain: true) { web.retry(download.id) }
        }
      default:
        round("Pause", "pause.fill", isMain: true, isOn: false) {}
      }
      round("Details", "info") { isShowingPage = true }
    }
  }

  private func round(_ title: LocalizedStringKey, _ symbol: String, isMain: Bool = false, isOn: Bool = true, action: @escaping () -> Void) -> some View {
    Button {
      Haptics.play(.tick)
      action()
    } label: {
      Image(systemName: symbol)
        .font(.system(size: 14, weight: .bold))
        .foregroundStyle(isMain ? AnyShapeStyle(.white) : AnyShapeStyle(.tint))
        .contentTransition(.symbolEffect(.replace))
        .frame(width: 34, height: 34)
        .background(isMain ? AnyShapeStyle(.tint) : AnyShapeStyle(.tint.opacity(0.14)), in: .circle)
        .frame(width: Metrics.touch, height: Metrics.touch)
        .contentShape(.rect)
    }
    .buttonStyle(.press)
    .disabled(!isOn)
    .opacity(isOn ? 1 : 0.35)
    .animation(Motion.considerate(Motion.light), value: isOn)
    .accessibilityLabel(title)
  }

  private func tap() {
    if openRow != nil { return openRow = nil }
    isShowingPage = true
  }

  /// A finished file, here, in the cloud or on a server, which removing can keep.
  private var hasFile: Bool { download.hasFinishedFile }

  private func askToRemove() {
    if hasFile {
      Haptics.play(.warning)
      isRemoving = true
    } else {
      remove(deletingFile: false)
    }
  }

  private func remove(deletingFile: Bool) {
    let id = download.id
    Task {
      do {
        try await web.remove(id, deletingFile: deletingFile)
      } catch {
        problem = error.localizedDescription
        Haptics.play(.failure)
      }
    }
  }

  private var leading: [SwipeAction] {
    if download.canPause || download.note.isHeld {
      return [SwipeAction(id: "pause", title: String(localized: "Pause"), symbol: "pause", tint: .orange) { web.pause(download.id) }]
    }
    if download.canResume {
      let isRetry = download.state == .failed
      return [
        SwipeAction(id: "resume", title: isRetry ? String(localized: "Try Again") : String(localized: "Resume"), symbol: isRetry ? "arrow.clockwise" : "play", tint: .upload) {
          if isRetry { web.retry(download.id) } else { web.resume(download.id) }
        }
      ]
    }
    return [SwipeAction(id: "files", title: String(localized: "Files"), symbol: "folder", tint: .download) { web.reveal(id: download.id) }]
  }

  private var trailing: [SwipeAction] {
    [SwipeAction(id: "remove", title: String(localized: "Remove"), symbol: "xmark", tint: .red, perform: askToRemove)]
  }

  @ViewBuilder private var menu: some View {
    if download.state == .done {
      if let url = download.fileURL {
        Button("Share…", systemImage: "square.and.arrow.up") { ShareSheet.present([url]) }
        Button("Open With", systemImage: "arrow.up.forward.app") { OpenIn.present(url) }
      }
      Button(download.note.cloud == nil ? "Show in Files" : "Show in Cloud Storage", systemImage: download.note.cloud == nil ? "folder" : "externaldrive.badge.icloud") {
        web.reveal(id: download.id)
      }
    }
    if download.canPause || download.note.isHeld { Button("Pause", systemImage: "pause") { web.pause(download.id) } }
    if download.canResume, !download.note.isHeld {
      Button(download.state == .failed ? "Try Again" : "Resume", systemImage: download.state == .failed ? "arrow.clockwise" : "play") {
        if download.state == .failed { web.retry(download.id) } else { web.resume(download.id) }
      }
    }
    if download.state != .queued, download.state != .done {
      Button("Start Over", systemImage: "arrow.counterclockwise") { web.startOver(download.id) }
    }
    if download.asksForSignIn || download.note.hasSignIn { Button("Sign In…", systemImage: "person.badge.key") { isSigningIn = true } }
    // A new address for the same file, such as after the link expired.
    if download.state != .done, download.state != .checking {
      Button("Replace Link…", systemImage: "link.badge.plus") { isReplacingLink = true }
    }
    // Their order in the queue decides which go first.
    if download.state != .done {
      Button("Move to Top", systemImage: "arrow.up.to.line") { web.move(download.id, to: 0) }
      Button("Move to Bottom", systemImage: "arrow.down.to.line") { web.move(download.id, to: Int.max) }
    }
    Button("Details", systemImage: "info.circle") { isShowingPage = true }
    Section {
      Button("Copy Link", systemImage: "link") {
        UIPasteboard.general.string = download.status.url.absoluteString
        Haptics.play(.success)
        navigator.say(String(localized: "Copied"), symbol: "link")
      }
      if ["http", "https"].contains(download.status.url.scheme?.lowercased() ?? "") {
        Button("Open in Browser", systemImage: "safari") { UIApplication.shared.open(download.status.url) }
      }
    }
    Section {
      Button("Remove from List", systemImage: "xmark", role: .destructive) { remove(deletingFile: false) }
      if hasFile { Button("Remove and Delete File", systemImage: "trash", role: .destructive) { askToRemove() } }
    }
  }
}

/// A file's picture where it has one once it's there, and otherwise the sign of its kind, on the tile videos have.
struct FileTile: View {
  let name: String
  var file: URL?
  let width: CGFloat
  var radius: CGFloat = 12
  @State private var image: CGImage?

  var body: some View {
    ZStack {
      Rectangle().fill(.quaternary)
      if let image {
        Image(decorative: image, scale: 2).resizable().scaledToFill()
      } else {
        Image(systemName: ContentKind(fileName: name)?.symbol ?? "doc")
          .font(.system(size: width * 0.22))
          .foregroundStyle(.secondary)
      }
    }
    .frame(width: width, height: (width * 9 / 16).rounded())
    .clipShape(.rect(cornerRadius: radius, style: .continuous))
    .accessibilityHidden(true)
    .task(id: file) {
      image = nil
      guard let file else { return }
      let request = QLThumbnailGenerator.Request(fileAt: file, size: CGSize(width: 128, height: 72), scale: 2, representationTypes: .thumbnail)
      image = try? await QLThumbnailGenerator.shared.generateBestRepresentation(for: request).cgImage
    }
  }
}

/// Everything about one web download: its connections with their speeds, the mirrors, the check, what the server said proves
/// the file is the same, its sign-in, where it goes, and whether iOS can go on with it while Swirl isn't open.
struct WebDownloadPage: View {
  @Environment(WebDownloadStore.self) private var web
  @Environment(CloudStore.self) private var cloud
  @Environment(TorrentStore.self) private var store
  @Environment(\.dismiss) private var dismiss
  let id: String
  @State private var mirror = ""
  @State private var checksum = ""
  @State private var problem: String?
  @State private var isSigningIn = false

  var body: some View {
    NavigationStack {
      Group {
        if let download = web.download(id) {
          form(download)
        } else {
          ContentUnavailableView("No Downloads", systemImage: "arrow.down.circle")
        }
      }
      .navigationTitle("Details")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
    }
  }

  private func form(_ download: WebDownload) -> some View {
    let status = download.status
    return Form {
      Section {
        Text(status.name).font(.headline).textSelection(.enabled)
        Text(WebDownloadStatus.describe(download)).monospacedDigit().foregroundStyle(download.state == .failed ? .red : .secondary)
        if let reason = download.reason { Text(reason).foregroundStyle(.secondary) }
        ForEach(download.warningMessages, id: \.self) { NoticeLabel(text: $0) }
        Text(status.url.absoluteString).font(.footnote).foregroundStyle(.secondary).textSelection(.enabled).lineLimit(4)
      }
      .listRowBackground(Color.cardFill)

      Section("Connections") {
        if status.connections.isEmpty { Text("No connections are open right now.").foregroundStyle(.secondary) }
        ForEach(status.connections) { connection in
          LabeledContent {
            Text(Format.rate(connection.speed)).monospacedDigit()
          } label: {
            Text([connection.host, WebDownloadStatus.transport(connection.transport)].compactMap(\.self).joined(separator: " · "))
            Text(WebDownloadStatus.part(connection)).monospacedDigit()
          }
        }
      }
      .listRowBackground(Color.cardFill)

      // Its own speed limit: WebDownloadLimitSection.swift.
      WebDownloadLimitSection(download: download)

      Section {
        ForEach(Array(status.sources.enumerated()), id: \.offset) { _, source in
          LabeledContent {
            Text(WebDownloadStatus.state(source))
          } label: {
            Text(source.host)
            Text(Self.line(source)).monospacedDigit()
            if let problem = source.problem?.errorDescription { Text(problem).foregroundStyle(.orange) }
          }
        }
        HStack {
          TextField("Add Mirror", text: $mirror, prompt: Text("Another address of the same file"))
            .keyboardType(.URL)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .onSubmit(addMirror)
          Button("Add", action: addMirror).disabled(mirror.allSatisfy(\.isWhitespace)).fingerSized()
        }
      } header: {
        Text("Mirrors")
      } footer: {
        Text("A mirror never gets this download’s sign-in.")
      }
      .listRowBackground(Color.cardFill)

      Section("Check") {
        if status.state == .checking {
          LabeledContent("Checking…") { Text(status.checked.map { Format.percent($0) } ?? "").monospacedDigit() }
        } else if let message = download.checkMessage {
          Label(message, systemImage: status.check.result == .matched ? "checkmark.seal.fill" : "questionmark.diamond")
        } else {
          Text("It’s checked once it’s complete.").foregroundStyle(.secondary)
        }
        HStack {
          TextField("Checksum", text: $checksum, prompt: Text("SHA-256 or SHA-512, as the website shows it"))
            .font(.callout.monospaced())
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .onSubmit(addChecksum)
          Button("Add", action: addChecksum).disabled(checksum.allSatisfy(\.isWhitespace)).fingerSized()
        }
      }
      .listRowBackground(Color.cardFill)

      Section("Server") {
        if let type = status.type { LabeledContent("Type") { Text(type).textSelection(.enabled) } }
        Text(WebDownloadStatus.continuing(status)).foregroundStyle(.secondary)
        ForEach(Array(status.sources.enumerated()), id: \.offset) { _, source in
          if let etag = source.validator?.etag {
            LabeledContent {
              Text(etag).font(.footnote.monospaced()).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
            } label: {
              Text(verbatim: "ETag")
              Text(source.host)
            }
          }
          if let modified = source.validator?.lastModified {
            LabeledContent {
              Text(modified.formatted(date: .abbreviated, time: .shortened))
            } label: {
              Text("Last Modified")
              Text(source.host)
            }
          }
        }
      }
      .listRowBackground(Color.cardFill)

      // A server's download goes on there, whatever this device does.
      if web.server == nil {
        Section("While Swirl Isn’t Open") {
          if let notice = web.systemNotice {
            NoticeLabel(text: notice, symbol: "exclamationmark.circle")
          } else if download.note.isWithSystem, download.state != .done {
            Label(String(localized: "iOS downloads part of it by itself, also while Swirl isn’t open."), systemImage: "arrow.down.circle.dotted")
          } else if download.state != .done {
            Text(Self.canGoOn(download) ? "When you leave Swirl, iOS goes on with the rest of this file by itself." : "iOS only goes on by itself with files from web servers that say their size and can continue, without a sign-in and not on their way to the cloud. This one waits for Swirl.")
              .foregroundStyle(.secondary)
          }
        }
        .listRowBackground(Color.cardFill)
      }

      Section("Sign In") {
        Text(download.note.hasSignIn ? "Saved for this download in Swirl’s encrypted store." : "None").foregroundStyle(.secondary)
        Button(download.note.hasSignIn ? "Change…" : "Sign In…") { isSigningIn = true }.fingerSized()
      }
      .listRowBackground(Color.cardFill)

      Section {
        LabeledContent("Saved To") { place(download) }
        if let category = store.shownCategories.category(download.note.category) { LabeledContent("Category", value: category.name) }
        LabeledContent("Added") { Text(status.added.formatted(date: .abbreviated, time: .shortened)) }
        if let finished = status.finished { LabeledContent("Completed") { Text(finished.formatted(date: .abbreviated, time: .shortened)) } }
        ForEach(download.note.results, id: \.self) { Label($0, systemImage: "checkmark.circle") }
        ForEach(download.note.problems, id: \.self) { NoticeLabel(text: $0) }
      }
      .listRowBackground(Color.cardFill)

      if let problem {
        Section { NoticeLabel(text: problem, symbol: "xmark.octagon.fill", tint: .red) }.listRowBackground(Color.cardFill)
      }
    }
    .canvasForm()
    .sheet(isPresented: $isSigningIn) { WebSignInSheet(download: download) }
  }

  /// Whether iOS's own downloads can take over what's missing: only from web servers, without a sign-in, not to the cloud, and
  /// with a size and a server that can continue (`BackgroundDownloads`).
  static func canGoOn(_ download: WebDownload) -> Bool {
    ["http", "https"].contains(download.status.url.scheme?.lowercased() ?? "") && !download.note.hasSignIn && download.note.cloud == nil
      && download.status.size != nil && download.status.canContinue
  }

  /// "Connections: 2 · 1.2 GB · Errors: 1".
  static func line(_ source: DownloadSourceStatus) -> String {
    var parts = [String(localized: "Connections: \(source.connections)")]
    if source.speed >= 1 { parts.append(Format.rate(source.speed)) }
    if source.received > 0 { parts.append(Format.bytes(source.received)) }
    if source.errors > 0 { parts.append(String(localized: "Errors: \(source.errors)")) }
    return parts.joined(separator: " · ")
  }

  @ViewBuilder private func place(_ download: WebDownload) -> some View {
    if let location = download.cloudLocation {
      Text(cloud.title(of: location))
    } else if let folder = download.status.file?.deletingLastPathComponent() ?? download.status.destination.folder {
      // Before its name is known there's no file, only the folder it goes to.
      Text(FilesApp.name(of: folder))
    }
  }

  private func addMirror() {
    let text = mirror
    guard !text.allSatisfy(\.isWhitespace) else { return }
    Task {
      do {
        try await web.addMirror(text, to: id)
        mirror = ""
        problem = nil
        Haptics.play(.success)
      } catch {
        problem = error.localizedDescription
        Haptics.play(.failure)
      }
    }
  }

  private func addChecksum() {
    let text = checksum
    guard !text.allSatisfy(\.isWhitespace) else { return }
    Task {
      do {
        try await web.addChecksum(text, to: id)
        checksum = ""
        problem = nil
        Haptics.play(.success)
      } catch {
        problem = error.localizedDescription
        Haptics.play(.failure)
      }
    }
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

  private var signIn: DownloadSignIn? { DownloadSignIn.typed(user: user, password: password, cookies: cookies, headers: headers) }

  var body: some View {
    NavigationStack {
      Form {
        Section {
          TextField("User Name", text: $user).textContentType(.username).textInputAutocapitalization(.never).autocorrectionDisabled()
          SecureField("Password", text: $password).textContentType(.password)
        } header: {
          if download.asksForSignIn, let message = download.status.message { Text(message) }
        }
        .listRowBackground(Color.cardFill)
        Section {
          TextField("Cookies", text: $cookies, prompt: Text("Cookies, as your browser sends them"), axis: .vertical)
            .lineLimit(2...4)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
          TextField("Headers", text: $headers, prompt: Text("Headers, one per line: “Name: value”"), axis: .vertical)
            .lineLimit(2...5)
            .font(.callout.monospaced())
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
        } footer: {
          Text("Kept only in Swirl’s encrypted store, and sent only to \(download.status.url.host(percentEncoded: false) ?? "").")
        }
        .listRowBackground(Color.cardFill)
        if download.note.hasSignIn {
          Section {
            Button("Remove Sign-In", role: .destructive) {
              web.setSignIn(nil, for: download.id)
              Haptics.play(.success)
              dismiss()
            }
          }
          .listRowBackground(Color.cardFill)
        }
      }
      .canvasForm()
      .navigationTitle("Sign In")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel", systemImage: "xmark") { dismiss() } } }
      .safeAreaInset(edge: .bottom) {
        BigButton(title: "Save", symbol: "lock") {
          web.setSignIn(signIn, for: download.id)
          Haptics.play(.success)
          dismiss()
        }
        .disabled(signIn == nil)
      }
    }
  }
}
