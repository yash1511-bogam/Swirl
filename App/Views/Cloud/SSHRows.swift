import AppKit
import CloudStorage
import SwiftUI

/// An SFTP connection's SSH options in its form: a key made in this Mac's Secure Enclave, whose private half never leaves
/// it; a certificate for the person's key; authorities whose host certificates prove the server; and a server it's reached
/// through, whose key is checked on its own. macOS's ssh uses the key through Swirl's own agent.
struct SSHRows: View {
  @Binding var account: CloudAccount
  let existing: CloudAccount?
  @State private var protection = DeviceKey.Protection.presence
  @State private var problem: String?
  @State private var authority = ""

  private var options: SSHOptions { account.ssh ?? SSHOptions() }

  private func change(_ edit: (inout SSHOptions) -> Void) {
    var options = options
    edit(&options)
    account.ssh = options.isEmpty ? nil : options
    problem = nil
  }

  var body: some View {
    LabeledContent("Key on This Device") { deviceKey }
    LabeledContent("Certificate") { certificate }
    LabeledContent("Trusted Authorities") { authorities }
    Toggle(
      "Connect Through Another Server",
      isOn: Binding(get: { options.jumpHost != nil }, set: { isOn in change { $0.jumpHost = isOn ? CloudAccount(provider: .sftp, name: "") : nil } }))
    if options.jumpHost != nil { jumpRows }
    if let problem { ProblemLabel(text: problem) }
  }

  @ViewBuilder private var deviceKey: some View {
    if let key = options.deviceKey {
      VStack(alignment: .leading, spacing: 6) {
        Text(verbatim: key.fingerprint)
          .font(.callout.monospaced())
          .textSelection(.enabled)
          .accessibilityLabel(Text("Fingerprint of the key"))
        if key.store != .secureEnclave {
          Text("This key is kept on another device, so it can’t sign in from here.").font(.callout).foregroundStyle(.orange)
        }
        HStack {
          Button("Copy Public Key") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(key.line, forType: .string)
          }
          Button("Remove Key", role: .destructive) { change { $0.deviceKey = nil } }
        }
        Text("Add the public key to the server’s authorized_keys file. Its private half never leaves this Mac.").font(.callout).foregroundStyle(.secondary)
      }
    } else if DeviceKey.canMake {
      HStack {
        Picker("Confirm With", selection: $protection) {
          Text("Don’t Ask").tag(DeviceKey.Protection.none)
          Text("Touch ID or Password").tag(DeviceKey.Protection.presence)
          Text("Touch ID Only").tag(DeviceKey.Protection.biometry)
        }
        .fixedSize()
        Button("Make Key", action: makeKey)
      }
    } else {
      Text("This Mac has no Secure Enclave, so it can’t keep a key of its own.").foregroundStyle(.secondary)
    }
  }

  private func makeKey() {
    do {
      let key = try DeviceKey.make(protection: protection, comment: SSHOptionsDraft.comment(device: Host.current().localizedName ?? "mac"))
      change { $0.deviceKey = key }
    } catch {
      problem = error.localizedDescription
    }
  }

  @ViewBuilder private var certificate: some View {
    VStack(alignment: .leading, spacing: 6) {
      if let text = options.certificate {
        if let read = try? UserCertificate(text) {
          VStack(alignment: .leading, spacing: 2) {
            Text(verbatim: read.certificate.identity).font(.callout.weight(.medium))
            Text(SSHOptionsDraft.principals(of: read.certificate)).font(.callout)
            Text(SSHOptionsDraft.validity(of: read.certificate)).font(.callout).foregroundStyle(read.certificate.isValid() ? Color.secondary : Color.red)
          }
          .accessibilityElement(children: .combine)
        } else {
          ProblemLabel(text: CloudError.invalidCertificate.localizedDescription)
        }
      }
      HStack {
        Button("Choose File…", action: chooseCertificate)
        Button("Paste") { setCertificate(NSPasteboard.general.string(forType: .string) ?? "") }
        if options.certificate != nil { Button("Remove", role: .destructive) { change { $0.certificate = nil } } }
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
      change { $0.certificate = text.trimmingCharacters(in: .whitespacesAndNewlines) }
    } catch {
      problem = error.localizedDescription
    }
  }

  @ViewBuilder private var authorities: some View {
    VStack(alignment: .leading, spacing: 6) {
      ForEach(options.trustedAuthorities, id: \.line) { authority in
        HStack {
          VStack(alignment: .leading, spacing: 1) {
            Text(authority.names.map { "\($0)" } ?? String(localized: "This server only")).font(.callout)
            Text(verbatim: authority.fingerprint).font(.caption.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
          }
          .accessibilityElement(children: .combine)
          Spacer()
          Button("Remove", role: .destructive) { change { $0.authorities = ($0.authorities ?? []).filter { $0 != authority.line } } }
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
    let line = authority.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !line.isEmpty else { return }
    guard !SSHOptions(authorities: [line]).trustedAuthorities.isEmpty else {
      problem = CloudError.invalidCertificate.localizedDescription
      return
    }
    change { $0.authorities = Array(Set(($0.authorities ?? []) + [line])).sorted().prefix(16).map { $0 } }
    authority = ""
  }

  /// The server in between: its address and its own credentials, which are kept like the connection's.
  @ViewBuilder private var jumpRows: some View {
    let kept = existing?.ssh?.jumpHost
    ForEach([CloudField.host, .port, .username, .password], id: \.self) { field in
      let value = Binding(
        get: { options.jumpHost?[field] ?? "" },
        set: { text in change { options in options.jumpHost?[field] = text } })
      let title = CloudProvider.sftp.title(of: field)
      let isKept = field.isCredential && kept?[field].isEmpty == false
      let prompt = isKept ? "••••••••••••" : field == .password ? String(localized: "Optional") : CloudProvider.sftp.example(of: field)
      if field.isSecret {
        SecureField(title, text: value, prompt: Text(prompt))
      } else {
        TextField(title, text: value, prompt: Text(prompt)).autocorrectionDisabled()
      }
    }
    LabeledContent(CloudProvider.sftp.title(of: .privateKey)) {
      HStack {
        let hasKey = options.jumpHost?[.privateKey].isEmpty == false || kept?[.privateKey].isEmpty == false
        Text(hasKey ? String(localized: "Added") : String(localized: "Optional")).foregroundStyle(.secondary)
        Button("Paste") {
          let text = NSPasteboard.general.string(forType: .string) ?? ""
          guard text.contains("PRIVATE KEY") else { return problem = CloudError.invalidPrivateKey.localizedDescription }
          change { $0.jumpHost?[.privateKey] = text }
        }
      }
    }
  }
}
