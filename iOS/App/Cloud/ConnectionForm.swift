import CloudStorage
import SwiftUI
import UniformTypeIdentifiers

/// What a cloud service needs to connect, or the details of a saved connection. A connection is only kept
/// after a file could really be saved there.
struct ConnectionForm: View {
  @Environment(TorrentStore.self) private var store
  @Environment(CloudStore.self) private var cloud
  @Environment(\.dismiss) private var dismiss
  private let existing: CloudAccount?
  @State private var account: CloudAccount
  @State private var connecting: Task<Void, Never>?
  @State private var problem: String?
  /// Of a server that's new, until the person says that it's the right one.
  @State private var fingerprint: String?
  /// It works, but there's something to know about it.
  @State private var cannotDelete = false
  @State private var isPickingKey = false
  /// Called when it's connected, or saved.
  private let onFinish: (CloudAccount) -> Void

  init(provider: CloudProvider, onFinish: @escaping (CloudAccount) -> Void) {
    existing = nil
    _account = State(initialValue: CloudAccount(provider: provider, name: "", values: [.security: FTPSecurity.explicitTLS.rawValue]))
    self.onFinish = onFinish
  }

  /// Saved credentials aren't shown again. Their fields start empty, and only replace what's saved when they're filled in.
  init(changing account: CloudAccount, onFinish: @escaping (CloudAccount) -> Void) {
    existing = account
    var shown = account
    for field in account.provider.fields where field.isCredential { shown[field] = "" }
    _account = State(initialValue: shown)
    self.onFinish = onFinish
  }

  private var provider: CloudProvider { account.provider }

  /// What would be saved: the fields, with credentials that were left empty taken from the saved connection.
  private var complete: CloudAccount {
    var result = account
    if let existing { for field in provider.fields where field.isCredential && account[field].isEmpty { result[field] = existing[field] } }
    if result.name.trimmingCharacters(in: .whitespaces).isEmpty { result.name = provider.title }
    // Another server has another key.
    if existing?[.host] != result[.host] || existing?[.port] != result[.port] { result.hostKey = nil }
    return result
  }

  var body: some View {
    NavigationStack {
      ScrollViewReader { form in
        Form {
          Section {
            VStack(spacing: 12) {
              CloudIcon(provider: provider, size: 72)
              Text(existing?.name ?? provider.title).font(.title2.weight(.bold))
              if existing == nil {
                Text(provider.guide).font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
                if let url = provider.guideURL { Link("Show Instructions", destination: url).font(.subheadline.weight(.semibold)) }
              }
            }
            .frame(maxWidth: .infinity)
            .listRowInsets(.init(top: 0, leading: 16, bottom: 0, trailing: 16))
            .listRowBackground(Color.clear)
          }
          Section {
            LabeledContent("Name") { TextField("Name", text: $account.name, prompt: Text(provider.title)).multilineTextAlignment(.trailing) }
            ForEach(provider.fields) { row($0) }
          }
          .listRowBackground(Color.cardFill)
          .disabled(connecting != nil || cannotDelete)
          // Every message is here, above the button, which would cover it on a small screen.
          Section { note.padding(.bottom, 12).id(Self.note).listRowBackground(Color.clear).listRowInsets(.init(top: 0, leading: 16, bottom: 0, trailing: 16)) }
            .listSectionSpacing(12)
        }
        .onChange(of: hasNews) { _, hasNews in
          guard hasNews else { return }
          Task {
            // It's only there once the form has made room for it, and the keyboard has gone.
            try? await Task.sleep(for: .milliseconds(350))
            withAnimation { form.scrollTo(Self.note, anchor: .bottom) }
          }
        }
        .canvasForm()
        .scrollDismissesKeyboard(.interactively)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel", systemImage: "xmark") { dismiss() } } }
        .barsOnTop()
        .safeAreaInset(edge: .bottom) {
          if cannotDelete {
            BigButton(title: "Done", symbol: "checkmark") { finish() }
          } else if connecting != nil {
            HStack(spacing: 12) {
              ProgressView()
              Text("Checking…")
              Spacer()
              Button("Cancel") { connecting?.cancel() }
            }
            .padding(16)
            .card(radius: 28)
            .padding(.horizontal, Metrics.margin)
            .padding(.bottom, 8)
          } else {
            BigButton(title: fingerprint != nil ? "Trust This Server" : existing == nil ? "Connect" : "Save", action: connect).disabled(complete.missingField != nil)
          }
        }
      }
    }
    .onDisappear { connecting?.cancel() }
    .fileImporter(isPresented: $isPickingKey, allowedContentTypes: [.item]) { result in
      if case .success(let url) = result { readKey(url) }
    }
  }

  private static let note = "note"
  /// Whether there's something to read that wasn't there before.
  private var hasNews: Bool { problem != nil || cannotDelete }

  @ViewBuilder private var note: some View {
    if let problem, let fingerprint {
      VStack(alignment: .leading, spacing: 8) {
        NoticeLabel(text: problem.replacing(fingerprint, with: "").trimmingCharacters(in: .whitespaces))
        // In one line, because a hyphen where it breaks would look like a part of it.
        Text(fingerprint).font(.callout.monospaced().weight(.medium)).lineLimit(1).minimumScaleFactor(0.4).textSelection(.enabled)
      }
    } else if let problem {
      NoticeLabel(text: problem, symbol: "xmark.octagon.fill", tint: .red)
    } else if cannotDelete {
      NoticeLabel(text: String(localized: "Connected. These credentials can’t delete files, so Swirl can’t either. A small test file is still in your storage."))
    } else if provider == .ftp, account[.security] == FTPSecurity.none.rawValue {
      NoticeLabel(text: String(localized: "Without encryption, others on the network can read your password and files. Only use this on a network you trust."))
    } else if existing != nil {
      Label("Saved credentials stay hidden. To replace one, enter a new one.", systemImage: "lock.shield").font(.footnote).foregroundStyle(.secondary)
    }
  }

  @ViewBuilder private func row(_ field: CloudField) -> some View {
    let value = Binding(get: { account[field] }, set: { account[field] = $0; problem = nil; fingerprint = nil })
    let title = provider.title(of: field)
    let isKept = field.isCredential && !(existing?[field].isEmpty ?? true)
    // The same dots for every length, so they give nothing away.
    let prompt = isKept ? "••••••••••••" : provider.isOptional(field) && field != .port ? String(localized: "Optional") : provider.example(of: field)
    switch field {
    case .security:
      Picker(title, selection: value) { ForEach(FTPSecurity.allCases, id: \.rawValue) { Text($0.title).tag($0.rawValue) } }
    case .privateKey:
      LabeledContent(title) {
        Menu(account[field].isEmpty ? (prompt.isEmpty ? String(localized: "Choose") : prompt) : String(localized: "Added")) {
          Button("Choose File…", systemImage: "document") { isPickingKey = true }
          Button("Paste", systemImage: "document.on.clipboard") { value.wrappedValue = UIPasteboard.general.string ?? "" }
        }
      }
    default:
      LabeledContent(title) {
        Group {
          if field.isSecret { SecureField(title, text: value, prompt: Text(prompt)) } else { TextField(title, text: value, prompt: Text(prompt)) }
        }
        .multilineTextAlignment(.trailing)
        .textInputAutocapitalization(.never)
        .autocorrectionDisabled()
        .keyboardType(field == .port ? .numberPad : field == .userEmail ? .emailAddress : field == .host ? .URL : .asciiCapable)
        .onSubmit(connect)
      }
    }
  }

  private func readKey(_ url: URL) {
    let isScoped = url.startAccessingSecurityScopedResource()
    defer { if isScoped { url.stopAccessingSecurityScopedResource() } }
    if let text = try? String(contentsOf: url, encoding: .utf8), text.contains("PRIVATE KEY") {
      account[.privateKey] = text
      problem = nil
    } else {
      problem = CloudError.invalidPrivateKey.localizedDescription
    }
  }

  private func connect() {
    guard connecting == nil, !cannotDelete, complete.missingField == nil else { return }
    let account = complete, trusted = fingerprint
    problem = nil
    fingerprint = nil
    connecting = Task {
      defer { connecting = nil }
      do {
        let canDelete = try await cloud.connect(account, trusting: trusted)
        if existing != nil { store.connectionChanged(account.id) }
        Haptics.play(.success)
        if canDelete { return finish() }
        // It's saved, so what was entered isn't needed here anymore.
        for field in provider.fields where field.isCredential { self.account[field] = "" }
        cannotDelete = true
      } catch is CancellationError {
      } catch {
        if case CloudError.unknownServer(_, let new) = error { fingerprint = new } else { Haptics.play(.failure) }
        problem = error.localizedDescription
      }
    }
  }

  private func finish() {
    onFinish(account)
    dismiss()
  }
}
