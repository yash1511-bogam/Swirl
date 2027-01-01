import CloudStorage
import SwiftUI

/// What a cloud service needs to connect, or the details of a saved connection, inside its row.
/// A connection is only kept after a file could really be saved there.
struct ConnectionForm: View {
  @Environment(TorrentStore.self) private var store
  @Environment(CloudStore.self) private var cloud
  private let existing: CloudAccount?
  @State private var account: CloudAccount
  @State private var connecting: Task<Void, Never>?
  @State private var problem: String?
  /// Of a server that's new, or whose key changed, until the person says that it's the right one.
  @State private var fingerprint: String?
  /// The fingerprint the person was given, to compare.
  @State private var typedFingerprint = ""
  /// It works, but there's something to know about it.
  @State private var cannotDelete = false
  /// The server that may get the password without encryption, once the person said so (`asksBeforePlainFTP`).
  @State private var plainAllowed: String?
  @State private var isAskingPlain = false
  /// Encrypting files before they're uploaded.
  @State private var encryption = EncryptionDraft()
  /// What the form changes of a paired server's SFTP options there, while its connections are shown (ServerMirror+Connections.swift).
  @State private var shell = ServerShellDraft()
  @State private var isPrepared = false
  /// Called when it's connected, or saved.
  private let onFinish: (CloudAccount) -> Void

  init(provider: CloudProvider, onFinish: @escaping (CloudAccount) -> Void) {
    existing = nil
    _account = State(initialValue: CloudAccount(provider: provider, name: "", values: [.security: provider == .smb ? SMBSecurity.automatic.rawValue : FTPSecurity.explicitTLS.rawValue]))
    self.onFinish = onFinish
  }

  /// Saved credentials aren't shown again. Their fields start empty, and only replace what's saved when they're filled in.
  init(changing account: CloudAccount, onFinish: @escaping (CloudAccount) -> Void) {
    existing = account
    var shown = account
    for field in account.provider.fields where field.isCredential { shown[field] = "" }
    SSHOptionsDraft.hide(&shown)
    _account = State(initialValue: shown)
    _encryption = State(initialValue: EncryptionDraft(account.encryption))
    self.onFinish = onFinish
  }

  private var provider: CloudProvider { account.provider }

  /// A paired server's connections are shown, which the server keeps (ServerMirror+Connections.swift).
  private var server: ServerMirror? { cloud.server }

  /// The first field that's still needed. A server's connection keeps the credentials it has, which never come here.
  private var missing: CloudField? { complete.missingField(keepingCredentials: server != nil && existing != nil) }

  /// Whether it can go: everything's there, and on a server, the right to manage it and a whole server in between.
  private var isReady: Bool { missing == nil && encryption.problem == nil && (server.map { $0.canChangeConnections && shell.isComplete } ?? true) }

  /// What would be saved: the fields, with credentials that were left empty taken from the saved connection.
  private var complete: CloudAccount {
    var result = account
    if let existing { for field in provider.fields where field.isCredential && account[field].isEmpty { result[field] = existing[field] } }
    if result.name.trimmingCharacters(in: .whitespaces).isEmpty { result.name = provider.title }
    // Another server has another key.
    if existing?[.host] != result[.host] || existing?[.port] != result[.port] { result.hostKey = nil }
    result.encryption = encryption.encryption
    SSHOptionsDraft.keep(existing, in: &result)
    return result
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 16) {
      if existing == nil {
        VStack(alignment: .leading, spacing: 4) {
          Text(provider.guide).foregroundStyle(.secondary)
          if let url = provider.guideURL { Link("Show Instructions", destination: url) }
        }
        .font(.callout)
      }
      Form {
        TextField("Name", text: $account.name, prompt: Text(provider.title))
        ForEach(provider.fields) { row($0) }
        if provider == .sftp {
          // A server's own SSH options: a key in this Mac's Secure Enclave can't sign for it.
          if server != nil { ServerSSHRows(draft: $shell) } else { SSHRows(account: $account, existing: existing) }
        }
        EncryptionRows(draft: $encryption)
      }
      .formStyle(.columns)
      .textFieldStyle(.roundedBorder)
      .disabled(connecting != nil || cannotDelete || server?.canChangeConnections == false)
      .onSubmit(connect)
      note.font(.callout)
      buttons
    }
    .frame(maxWidth: 560, alignment: .leading)
    .fixedSize(horizontal: false, vertical: true)
    .onAppear(perform: prepareForServer)
    .confirmationDialog("Send Your Password Without Encryption?", isPresented: $isAskingPlain) {
      Button("Connect Without Encryption") {
        plainAllowed = complete[.host] + ":" + complete[.port]
        connect()
      }
    } message: {
      Text("Without encryption, others on the network can read your password and files. Only use this on a network you trust.")
    }
    .onDisappear { connecting?.cancel() }
  }

  @ViewBuilder private var note: some View {
    if let server, !server.canChangeConnections {
      ProblemLabel(
        text: String(localized: "Connections of “\(server.link.name)”. This Mac may only look at them: adding and changing them needs the right to manage on the server."),
        isWarning: true)
    } else if let problem, let fingerprint {
      ServerKeyCheck(text: problem, fingerprint: fingerprint, typed: $typedFingerprint)
    } else if let problem {
      ProblemLabel(text: problem)
    } else if cannotDelete {
      ProblemLabel(
        text: String(localized: "Connected. These credentials can’t delete files, so Swirl can’t either. A small test file is still in your storage."),
        isWarning: true)
    } else if provider == .smb, SMBSecurity(account) == .guest {
      ProblemLabel(text: SMBSecurity.guestWarning, isWarning: true)
    } else if account.isUnencrypted {
      ProblemLabel(
        text: String(localized: "Without encryption, others on the network can read your password and files. Only use this on a network you trust."),
        isWarning: true)
    } else if existing != nil {
      Label("Saved credentials stay hidden. To replace one, enter a new one.", systemImage: "lock.shield").foregroundStyle(.secondary)
    }
  }

  private var buttons: some View {
    HStack(spacing: 10) {
      if connecting != nil {
        ProgressView().controlSize(.small)
        Text("Checking…").foregroundStyle(.secondary)
      }
      Spacer()
      if cannotDelete {
        Button("Done") { onFinish(account) }
      } else {
        if let connecting { Button("Cancel") { connecting.cancel() } }
        Button(fingerprint != nil ? "Trust This Server" : existing == nil ? "Connect" : "Save", action: connect)
          .buttonStyle(.borderedProminent)
          .disabled(connecting != nil || !isReady)
      }
    }
  }

  @ViewBuilder private func row(_ field: CloudField) -> some View {
    let value = Binding(get: { account[field] }, set: { account[field] = $0; problem = nil; fingerprint = nil })
    let title = provider.title(of: field)
    // A server never sends the credentials it keeps, so each one of its connections is there.
    let isKept = field.isCredential && (server != nil ? existing != nil : !(existing?[field].isEmpty ?? true))
    // The same dots for every length, so they give nothing away.
    let prompt = isKept ? "••••••••••••" : provider.isOptional(field) && field != .port ? String(localized: "Optional") : provider.example(of: field)
    switch field {
    case .security where provider == .smb:
      Picker(title, selection: value) { ForEach(SMBSecurity.allCases, id: \.rawValue) { Text($0.title).tag($0.rawValue) } }
    case .security:
      Picker(title, selection: value) { ForEach(FTPSecurity.allCases, id: \.rawValue) { Text($0.title).tag($0.rawValue) } }
    case .privateKey:
      LabeledContent(title) {
        HStack {
          Text(account[field].isEmpty ? prompt : String(localized: "Added")).foregroundStyle(.secondary)
          Button("Choose File…") { choosePrivateKey(value) }
          Button("Paste") { value.wrappedValue = NSPasteboard.general.string(forType: .string) ?? "" }
        }
      }
    case _ where field.isSecret: SecureField(title, text: value, prompt: Text(prompt))
    default: TextField(title, text: value, prompt: Text(prompt)).autocorrectionDisabled()
    }
  }

  private func choosePrivateKey(_ value: Binding<String>) {
    let panel = NSOpenPanel()
    panel.showsHiddenFiles = true
    panel.message = String(localized: "Choose your private key. It’s often in the hidden folder .ssh.")
    guard panel.runModal() == .OK, let url = panel.url else { return }
    if let text = try? String(contentsOf: url, encoding: .utf8), text.contains("PRIVATE KEY") {
      value.wrappedValue = text
    } else {
      problem = CloudError.invalidPrivateKey.localizedDescription
    }
  }

  private func connect() {
    guard connecting == nil, !cannotDelete, isReady else { return }
    // The password only goes without encryption once the person said so.
    if complete.asksBeforePlainFTP(replacing: existing), plainAllowed != complete[.host] + ":" + complete[.port] {
      isAskingPlain = true
      return
    }
    let account = complete, shown = fingerprint, options = provider == .sftp ? shell : nil
    let trusted = shown.map { typedFingerprint.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? $0 : typedFingerprint }
    problem = nil
    fingerprint = nil
    connecting = Task {
      defer { connecting = nil }
      do {
        let canDelete = try await cloud.connect(account, trusting: trusted, shell: options)
        if existing != nil { store.connectionChanged(account.id) }
        if canDelete { return onFinish(account) }
        // It's saved, so what was entered isn't needed here anymore.
        for field in provider.fields where field.isCredential { self.account[field] = "" }
        encryption.clearTyped()
        cannotDelete = true
      } catch is CancellationError {
      } catch {
        // What was typed stays while it's about the same key, so it can be corrected.
        if let new = error.fingerprintToCompare {
          if new != shown { typedFingerprint = "" }
          fingerprint = new
        }
        problem = error.localizedDescription
      }
    }
  }

  /// A paired server's connection: how it encrypts its files and its SSH options there, as the server's state says, without
  /// the passwords, which stay there.
  private func prepareForServer() {
    guard !isPrepared, let server, let existing else { return }
    isPrepared = true
    let saved = server.saved(existing.id)
    shell = ServerShellDraft(saved)
    if let settings = saved?.encryption?.settings { encryption = EncryptionDraft(server: settings) }
  }
}
