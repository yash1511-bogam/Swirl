import CloudStorage
import SwiftUI
import UniformTypeIdentifiers

/// An SFTP connection's SSH options in its form: a key made in the Secure Enclave, whose private half never leaves this
/// iPhone or iPad; a certificate for the person's key; authorities whose host certificates prove the server; and a server it's
/// reached through, whose key is checked on its own.
struct SSHSection: View {
  @Binding var account: CloudAccount
  let existing: CloudAccount?
  @State private var protection = DeviceKey.Protection.presence
  @State private var problem: String?
  @State private var authority = ""
  @State private var isPickingCertificate = false

  private var options: SSHOptions { account.ssh ?? SSHOptions() }

  private func change(_ edit: (inout SSHOptions) -> Void) {
    var options = options
    edit(&options)
    account.ssh = options.isEmpty ? nil : options
    problem = nil
  }

  var body: some View {
    Section {
      deviceKey
    } header: {
      Text("Key on This Device")
    } footer: {
      Text("Add the public key to the server’s authorized_keys file. Its private half never leaves this device.")
    }
    .listRowBackground(Color.cardFill)
    Section("Certificate") { certificate }
      .listRowBackground(Color.cardFill)
      .fileImporter(isPresented: $isPickingCertificate, allowedContentTypes: [.data, .text]) { result in
        guard case .success(let url) = result else { return }
        let isAllowed = url.startAccessingSecurityScopedResource()
        defer { if isAllowed { url.stopAccessingSecurityScopedResource() } }
        // A certificate is a line; anything much larger isn't one.
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe), data.count <= 32_768 else {
          return problem = CloudError.invalidCertificate.localizedDescription
        }
        setCertificate(String(decoding: data, as: UTF8.self))
      }
    Section {
      authorities
    } header: {
      Text("Trusted Authorities")
    } footer: {
      Text("Servers whose host certificate one of these signed for their name are trusted without saying yes to their key.")
    }
    .listRowBackground(Color.cardFill)
    Section {
      Toggle(
        "Connect Through Another Server",
        isOn: Binding(get: { options.jumpHost != nil }, set: { isOn in change { $0.jumpHost = isOn ? CloudAccount(provider: .sftp, name: "") : nil } }))
      if options.jumpHost != nil { jumpRows }
      if let problem { Text(problem).foregroundStyle(.red).font(.callout) }
    }
    .listRowBackground(Color.cardFill)
  }

  @ViewBuilder private var deviceKey: some View {
    if let key = options.deviceKey {
      Text(verbatim: key.fingerprint)
        .font(.callout.monospaced())
        .textSelection(.enabled)
        .accessibilityLabel(Text("Fingerprint of the key"))
      if key.store != .secureEnclave {
        Text("This key is kept on another device, so it can’t sign in from here.").foregroundStyle(.orange)
      }
      ShareLink(item: key.line) { Label("Share Public Key", systemImage: "square.and.arrow.up") }
      Button("Copy Public Key", systemImage: "doc.on.doc") { UIPasteboard.general.string = key.line }
      Button("Remove Key", systemImage: "trash", role: .destructive) { change { $0.deviceKey = nil } }
    } else if DeviceKey.canMake {
      Picker("Confirm With", selection: $protection) {
        Text("Don’t Ask").tag(DeviceKey.Protection.none)
        Text("Face ID, Touch ID or Passcode").tag(DeviceKey.Protection.presence)
        Text("Face ID or Touch ID Only").tag(DeviceKey.Protection.biometry)
      }
      Button("Make Key", systemImage: "key", action: makeKey)
    } else {
      Text("This device has no Secure Enclave, so it can’t keep a key of its own.").foregroundStyle(.secondary)
    }
  }

  private func makeKey() {
    do {
      let key = try DeviceKey.make(protection: protection, comment: SSHOptionsDraft.comment(device: UIDevice.current.model))
      change { $0.deviceKey = key }
    } catch {
      problem = error.localizedDescription
    }
  }

  @ViewBuilder private var certificate: some View {
    if let text = options.certificate {
      if let read = try? UserCertificate(text) {
        VStack(alignment: .leading, spacing: 2) {
          Text(verbatim: read.certificate.identity).font(.callout.weight(.medium))
          Text(SSHOptionsDraft.principals(of: read.certificate)).font(.callout)
          Text(SSHOptionsDraft.validity(of: read.certificate)).font(.callout).foregroundStyle(read.certificate.isValid() ? Color.secondary : Color.red)
        }
        .accessibilityElement(children: .combine)
      } else {
        Text(CloudError.invalidCertificate.localizedDescription).foregroundStyle(.red)
      }
    }
    Button("Choose File…", systemImage: "doc") { isPickingCertificate = true }
    Button("Paste", systemImage: "doc.on.clipboard") { setCertificate(UIPasteboard.general.string ?? "") }
    if options.certificate != nil { Button("Remove", systemImage: "trash", role: .destructive) { change { $0.certificate = nil } } }
  }

  private func setCertificate(_ text: String) {
    do {
      _ = try UserCertificate(text)
      change { $0.certificate = text.trimmingCharacters(in: .whitespacesAndNewlines) }
    } catch {
      problem = error.localizedDescription
    }
  }

  @ViewBuilder private var authorities: some View {
    ForEach(options.trustedAuthorities, id: \.line) { authority in
      VStack(alignment: .leading, spacing: 1) {
        Text(authority.names.map { "\($0)" } ?? String(localized: "This server only"))
        Text(verbatim: authority.fingerprint).font(.caption.monospaced()).foregroundStyle(.secondary)
      }
      .accessibilityElement(children: .combine)
      .swipeActions { Button("Remove", role: .destructive) { change { $0.authorities = ($0.authorities ?? []).filter { $0 != authority.line } } } }
      .contextMenu { Button("Remove", systemImage: "trash", role: .destructive) { change { $0.authorities = ($0.authorities ?? []).filter { $0 != authority.line } } } }
    }
    TextField("Authority", text: $authority, prompt: Text("Paste an authority’s public key"))
      .textInputAutocapitalization(.never)
      .autocorrectionDisabled()
      .onSubmit(addAuthority)
    Button("Add", systemImage: "plus", action: addAuthority).disabled(authority.trimmingCharacters(in: .whitespaces).isEmpty)
  }

  private func addAuthority() {
    let line = authority.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !line.isEmpty else { return }
    guard !SSHOptions(authorities: [line]).trustedAuthorities.isEmpty else { return problem = CloudError.invalidCertificate.localizedDescription }
    change { $0.authorities = Array(Set(($0.authorities ?? []) + [line])).sorted().prefix(16).map { $0 } }
    authority = ""
  }

  /// The server in between: its address and its own credentials, which are kept like the connection's.
  @ViewBuilder private var jumpRows: some View {
    let kept = existing?.ssh?.jumpHost
    ForEach([CloudField.host, .port, .username, .password], id: \.self) { field in
      let value = Binding(get: { options.jumpHost?[field] ?? "" }, set: { text in change { options in options.jumpHost?[field] = text } })
      let title = CloudProvider.sftp.title(of: field)
      let isKept = field.isCredential && kept?[field].isEmpty == false
      let prompt = isKept ? "••••••••••••" : field == .password ? String(localized: "Optional") : CloudProvider.sftp.example(of: field)
      LabeledContent(title) {
        Group {
          if field.isSecret {
            SecureField(title, text: value, prompt: Text(prompt))
          } else {
            TextField(title, text: value, prompt: Text(prompt))
              .textInputAutocapitalization(.never)
              .autocorrectionDisabled()
              .keyboardType(field == .port ? .numberPad : field == .host ? .URL : .default)
          }
        }
        .multilineTextAlignment(.trailing)
      }
    }
    Button(
      options.jumpHost?[.privateKey].isEmpty == false || kept?[.privateKey].isEmpty == false ? LocalizedStringKey("Replace Private Key") : LocalizedStringKey("Paste Private Key"),
      systemImage: "key"
    ) {
      let text = UIPasteboard.general.string ?? ""
      guard text.contains("PRIVATE KEY") else { return problem = CloudError.invalidPrivateKey.localizedDescription }
      change { $0.jumpHost?[.privateKey] = text }
    }
  }
}
