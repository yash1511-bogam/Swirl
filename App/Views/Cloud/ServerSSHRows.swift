import AppKit
import CloudStorage
import SwiftUI

/// A paired server's SFTP connection's SSH options in its form, from afar: its certificate, the authorities that vouch for
/// its server, and the server in between. A key in this Mac's Secure Enclave only signs on this Mac, so a password or a private
/// key goes instead, which the server keeps in its own encrypted store. What the server keeps isn't shown, and stays.
struct ServerSSHRows: View {
  @Binding var draft: ServerShellDraft
  @State private var problem: String?
  @State private var authority = ""

  var body: some View {
    LabeledContent {
      VStack(alignment: .leading, spacing: 6) {
        if let key = draft.serversKey {
          Text("The server signs in with a key of its own, which stays there: \(key)").textSelection(.enabled)
        }
        Text("A key in this Mac’s Secure Enclave can’t sign in for the server. Use a password, or paste or choose a private key: the server keeps it in its own encrypted store.")
          .foregroundStyle(.secondary)
      }
      .font(.callout)
      .fixedSize(horizontal: false, vertical: true)
      .frame(maxWidth: .infinity, alignment: .leading)
    } label: {
      EmptyView()
    }
    LabeledContent("Certificate") { certificate }
    LabeledContent("Trusted Authorities") { authorities }
    Toggle("Connect Through Another Server", isOn: $draft.isThrough)
    if draft.isThrough { jumpRows }
    if let problem { ProblemLabel(text: problem) }
  }

  @ViewBuilder private var certificate: some View {
    VStack(alignment: .leading, spacing: 6) {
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
      HStack {
        Button("Choose File…", action: chooseCertificate)
        Button("Paste") { setCertificate(NSPasteboard.general.string(forType: .string) ?? "") }
        if draft.chosenCertificate != nil || draft.savedCertificate != nil {
          // Only the server's needs removing there: one that was just chosen isn't sent at all.
          Button("Remove", role: .destructive) { draft.certificate = draft.saved.certificate == nil ? nil : "" }
        }
      }
    }
  }

  private func chooseCertificate() {
    let panel = NSOpenPanel()
    panel.showsHiddenFiles = true
    panel.message = String(localized: "Choose the certificate for your key. Its name usually ends in -cert.pub.")
    guard panel.runModal() == .OK, let url = panel.url, let text = try? String(contentsOf: url, encoding: .utf8) else { return }
    setCertificate(text)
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
    VStack(alignment: .leading, spacing: 6) {
      ForEach(draft.authorities, id: \.self) { line in
        let shown = draft.authority(line)
        HStack {
          VStack(alignment: .leading, spacing: 1) {
            Text(shown?.names.map { "\($0)" } ?? String(localized: "This server only")).font(.callout)
            Text(verbatim: shown?.fingerprint ?? "").font(.caption.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
          }
          .accessibilityElement(children: .combine)
          Spacer()
          Button("Remove", role: .destructive) { draft.authorities.removeAll { $0 == line } }
        }
      }
      HStack {
        TextField("Authority", text: $authority, prompt: Text("Paste an authority’s public key")).autocorrectionDisabled()
          .onSubmit(addAuthority)
        Button("Add", action: addAuthority).disabled(authority.trimmingCharacters(in: .whitespaces).isEmpty)
      }
      Text("Servers whose host certificate one of these signed for their name are trusted without saying yes to their key.")
        .font(.callout).foregroundStyle(.secondary)
    }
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
      if field.isSecret {
        SecureField(title, text: value, prompt: Text(prompt))
      } else {
        TextField(title, text: value, prompt: Text(prompt)).autocorrectionDisabled()
      }
    }
    LabeledContent(CloudProvider.sftp.title(of: .privateKey)) {
      HStack {
        let hasKey = draft.jump[.privateKey]?.isEmpty == false || kept?.hasKey == true
        Text(hasKey ? String(localized: "Added") : String(localized: "Optional")).foregroundStyle(.secondary)
        Button("Paste") {
          let text = NSPasteboard.general.string(forType: .string) ?? ""
          guard text.contains("PRIVATE KEY") else { return problem = CloudError.invalidPrivateKey.localizedDescription }
          draft.jump[.privateKey] = text
          problem = nil
        }
      }
    }
  }
}
