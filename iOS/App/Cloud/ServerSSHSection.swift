import CloudStorage
import SwiftUI
import UniformTypeIdentifiers

/// A paired server's SFTP connection's SSH options in its form, from afar: its certificate, the authorities that vouch for
/// its server, and the server in between. A key in this device's Secure Enclave only signs here, so a password or a private key
/// goes instead, which the server keeps in its own encrypted store. What the server keeps isn't shown, and stays.
struct ServerSSHSection: View {
  @Binding var draft: ServerShellDraft
  @State private var problem: String?
  @State private var authority = ""
  @State private var isPickingCertificate = false

  var body: some View {
    Section {
      if let key = draft.serversKey {
        Text("The server signs in with a key of its own, which stays there: \(key)").font(.callout).textSelection(.enabled)
      }
      Text("A key in this device’s Secure Enclave can’t sign in for the server. Use a password, or paste or choose a private key: the server keeps it in its own encrypted store.")
        .font(.callout)
        .foregroundStyle(.secondary)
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
      Toggle("Connect Through Another Server", isOn: $draft.isThrough)
      if draft.isThrough { jumpRows }
      if let problem { Text(problem).foregroundStyle(.red).font(.callout) }
    }
    .listRowBackground(Color.cardFill)
  }

  @ViewBuilder private var certificate: some View {
    if let chosen = draft.chosenCertificate?.certificate {
      VStack(alignment: .leading, spacing: 2) {
        Text(verbatim: chosen.identity).font(.callout.weight(.medium))
        Text(SSHOptionsDraft.principals(of: chosen)).font(.callout)
        Text(SSHOptionsDraft.validity(of: chosen)).font(.callout).foregroundStyle(chosen.isValid() ? Color.secondary : Color.red)
      }
      .accessibilityElement(children: .combine)
    } else if let saved = draft.savedCertificate {
      VStack(alignment: .leading, spacing: 2) {
        Text(verbatim: saved.identity).font(.callout.weight(.medium))
        Text(ServerShellDraft.principals(of: saved)).font(.callout)
        Text(ServerShellDraft.validity(of: saved)).font(.callout).foregroundStyle(saved.isValid ? Color.secondary : Color.red)
      }
      .accessibilityElement(children: .combine)
    }
    Button("Choose File…", systemImage: "doc") { isPickingCertificate = true }
    Button("Paste", systemImage: "doc.on.clipboard") { setCertificate(UIPasteboard.general.string ?? "") }
    if draft.chosenCertificate != nil || draft.savedCertificate != nil {
      // Only the server's needs removing there: one that was just chosen isn't sent at all.
      Button("Remove", systemImage: "trash", role: .destructive) { draft.certificate = draft.saved.certificate == nil ? nil : "" }
    }
  }

  private func setCertificate(_ text: String) {
    do {
      _ = try UserCertificate(text)
      draft.certificate = text.trimmingCharacters(in: .whitespacesAndNewlines)
      problem = nil
    } catch {
      problem = error.localizedDescription
    }
  }

  @ViewBuilder private var authorities: some View {
    ForEach(draft.authorities, id: \.self) { line in
      let shown = draft.authority(line)
      VStack(alignment: .leading, spacing: 1) {
        Text(shown?.names.map { "\($0)" } ?? String(localized: "This server only"))
        Text(verbatim: shown?.fingerprint ?? "").font(.caption.monospaced()).foregroundStyle(.secondary)
      }
      .accessibilityElement(children: .combine)
      .swipeActions { Button("Remove", role: .destructive) { draft.authorities.removeAll { $0 == line } } }
      .contextMenu { Button("Remove", systemImage: "trash", role: .destructive) { draft.authorities.removeAll { $0 == line } } }
    }
    TextField("Authority", text: $authority, prompt: Text("Paste an authority’s public key"))
      .textInputAutocapitalization(.never)
      .autocorrectionDisabled()
      .onSubmit(addAuthority)
    Button("Add", systemImage: "plus", action: addAuthority).disabled(authority.trimmingCharacters(in: .whitespaces).isEmpty)
  }

  private func addAuthority() {
    guard !authority.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
    guard draft.addAuthority(authority) else { return problem = CloudError.invalidCertificate.localizedDescription }
    authority = ""
    problem = nil
  }

  /// The server in between: its address and its own credentials, which the server keeps like the connection's.
  @ViewBuilder private var jumpRows: some View {
    let kept = draft.saved.jump
    ForEach([CloudField.host, .port, .username, .password], id: \.self) { field in
      let value = Binding(get: { draft.jump[field] ?? "" }, set: { text in draft.jump[field] = text })
      let title = CloudProvider.sftp.title(of: field)
      let isKept = field == .username ? kept?.hasUsername == true : field == .password ? kept?.hasPassword == true : false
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
      draft.jump[.privateKey]?.isEmpty == false || kept?.hasKey == true ? LocalizedStringKey("Replace Private Key") : LocalizedStringKey("Paste Private Key"),
      systemImage: "key"
    ) {
      let text = UIPasteboard.general.string ?? ""
      guard text.contains("PRIVATE KEY") else { return problem = CloudError.invalidPrivateKey.localizedDescription }
      draft.jump[.privateKey] = text
      problem = nil
    }
  }
}
