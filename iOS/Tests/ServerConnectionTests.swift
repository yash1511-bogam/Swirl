import CloudStorage
import Foundation
import RemoteKit
import Testing
@testable import Swirl

/// A paired server's cloud connection from this device's forms (ServerMirror+Connections.swift): what goes with `cloud.connect`,
/// the credentials the server keeps, the encryption that's turned off, the SSH options that changed, and the server's errors in
/// this device's words.
@MainActor
@Suite struct ServerConnectionTests {
  private let id = UUID(uuidString: "8C1F1E9A-5B7D-4C2A-9F3E-2D6B7A1C0E4F")!

  @Test func aNewConnectionSendsEveryField() {
    let account = CloudAccount(id: id, provider: .s3, name: "Films", values: [.keyID: "AKIA", .secretKey: "secret", .region: "eu-central-1", .bucket: "films"])
    let form = ServerConnecting.form(account, existing: nil, saved: nil, shell: nil, trusting: nil)
    #expect(form.id == id)
    #expect(form.provider == "s3")
    #expect(form.name == "Films")
    #expect(form.values == ["keyID": "AKIA", "secretKey": "secret", "region": "eu-central-1", "bucket": "films"])
    #expect(form.encryption == nil)
    #expect(form.shell == nil)
    #expect(form.trusts == nil)
  }

  @Test func aChangeKeepsTheCredentialsThatAreLeftEmpty() {
    let existing = CloudAccount(id: id, provider: .sftp, name: "NAS", values: [.host: "nas.local", .port: "22"])
    let changed = CloudAccount(id: id, provider: .sftp, name: "NAS", values: [.host: "nas.local", .port: "", .username: "", .password: "new"])
    let form = ServerConnecting.form(changed, existing: existing, saved: nil, shell: nil, trusting: "SHA256:abc")
    // An emptied port goes, so that it's emptied there too.
    #expect(form.values == ["host": "nas.local", "port": "", "password": "new"])
    #expect(form.trusts == "SHA256:abc")
  }

  @Test func encryptionGoesWhenItsOnOrTurnedOff() throws {
    let saved = RemoteConnectionForm.Saved(account: ["encryption": ["names": "obfuscate", "folderNames": false, "encoding": "base64", "folder": "Vault", "hasSalt": true]])
    var draft = EncryptionDraft(server: try #require(saved.encryption).settings)
    // The server keeps its passwords, so none has to be typed.
    #expect(draft.isOn)
    #expect(draft.hasSavedPassword)
    #expect(draft.problem == nil)
    #expect(draft.names == .obfuscate)
    #expect(!draft.changesHowFilesAreRead)
    let existing = CloudAccount(id: id, provider: .s3, name: "Films")
    var account = existing
    account.encryption = draft.encryption
    let kept = ServerConnecting.form(account, existing: existing, saved: saved, shell: nil, trusting: nil)
    #expect(kept.encryption == RemoteConnectionForm.Encryption(isOn: true, names: "obfuscate", encryptsFolderNames: false, encoding: "base64", folder: "Vault"))
    // A new password changes how the files are read.
    draft.password = "new one"
    draft.repeated = "new one"
    #expect(draft.changesHowFilesAreRead)
    // Turned off, it says so; never encrypted, it says nothing.
    draft.isOn = false
    account.encryption = draft.encryption
    #expect(ServerConnecting.form(account, existing: existing, saved: saved, shell: nil, trusting: nil).encryption == .off)
    #expect(ServerConnecting.form(account, existing: existing, saved: nil, shell: nil, trusting: nil).encryption == nil)
  }

  @Test func credentialsTheServerKeepsArentMissing() {
    let s3 = CloudAccount(id: id, provider: .s3, name: "Films", values: [.region: "eu", .bucket: "films"])
    #expect(s3.missingField == .keyID)
    #expect(s3.missingField(keepingCredentials: true) == nil)
    #expect(CloudAccount(provider: .s3, name: "", values: [.region: "eu"]).missingField(keepingCredentials: true) == .bucket)
    let guest = CloudAccount(provider: .smb, name: "", values: [.host: "nas", .security: SMBSecurity.guest.rawValue])
    #expect(guest.missingField(keepingCredentials: true) == .share)
  }

  @Test func theSSHOptionsSendOnlyWhatChanged() {
    let saved = RemoteConnectionForm.Saved(account: [
      "ssh": [
        "authorities": [["line": "@cert-authority *.example.org ssh-ed25519 AAAA", "fingerprint": "SHA256:ca", "names": "*.example.org"]],
        "jump": ["host": "bastion", "port": "2222", "hasUsername": true, "hasPassword": true],
        "certificate": ["identity": "anna", "principals": ["anna"], "isValid": true],
      ]
    ])
    var draft = ServerShellDraft(saved)
    #expect(draft.isThrough)
    #expect(draft.isComplete)
    #expect(draft.savedCertificate?.identity == "anna")
    #expect(draft.authority("@cert-authority *.example.org ssh-ed25519 AAAA")?.fingerprint == "SHA256:ca")
    // Nothing changed: the server in between goes with empty credentials, which keep the saved ones.
    var shell = draft.shell
    #expect(shell.certificate == nil)
    #expect(shell.authorities == nil)
    #expect(shell.jump == .through(["host": "bastion", "port": "2222", "username": "", "password": "", "privateKey": ""]))
    draft.certificate = ""
    draft.authorities = []
    draft.isThrough = false
    shell = draft.shell
    #expect(shell.certificate == "")
    #expect(shell.authorities == [])
    #expect(shell.jump == RemoteConnectionForm.Shell.Jump.none)
    #expect(draft.savedCertificate == nil)
    // A server in between needs a name and a user, and a password or a key.
    var new = ServerShellDraft()
    #expect(new.shell == RemoteConnectionForm.Shell())
    new.isThrough = true
    new.jump[.host] = "bastion"
    #expect(!new.isComplete)
    new.jump[.username] = "anna"
    #expect(!new.isComplete)
    new.jump[.password] = "pw"
    #expect(new.isComplete)
    let isAdded = new.addAuthority("not an authority")
    #expect(!isAdded)
    #expect(new.authorities.isEmpty)
  }

  @Test func onlySFTPSendsSSHOptionsAndNeverThisDevicesOwn() {
    var draft = ServerShellDraft()
    draft.certificate = "ssh-ed25519-cert-v01@openssh.com AAAA"
    var sftp = CloudAccount(id: id, provider: .sftp, name: "NAS", values: [.host: "nas"])
    // The connection's own options are this device's, and never go.
    sftp.ssh = SSHOptions(authorities: ["ssh-ed25519 AAAA"])
    #expect(ServerConnecting.form(sftp, existing: nil, saved: nil, shell: draft, trusting: nil).shell?.certificate == "ssh-ed25519-cert-v01@openssh.com AAAA")
    #expect(ServerConnecting.form(sftp, existing: nil, saved: nil, shell: nil, trusting: nil).arguments["ssh"] == nil)
    let ftp = CloudAccount(id: id, provider: .ftp, name: "FTP", values: [.host: "ftp"])
    #expect(ServerConnecting.form(ftp, existing: nil, saved: nil, shell: draft, trusting: nil).shell == nil)
  }

  @Test func theServersErrorsInThisDevicesWords() {
    let refused = ServerConnecting.explained(RemoteError.forbidden, server: "NAS") as? ServerLinkError
    #expect(refused?.errorDescription == ServerLinkError.connectHere.errorDescription)
    let vault = RemoteError.failed(RemoteFailure(code: "vaultUnavailable", message: "This Mac can’t protect your keys with its Secure Enclave, so they weren’t saved."))
    #expect(ServerConnecting.explained(vault, server: "NAS") as? ServerConnectionProblem == .keepsNoPasswords("NAS"))
    let question = RemoteError.failed(RemoteFailure(code: "questionUnanswered", message: "…"))
    #expect(ServerConnecting.explained(question, server: "NAS") as? ServerConnectionProblem == .asksSomething("NAS"))
    // The engine's other words stay the server's.
    let other = RemoteError.failed(RemoteFailure(code: "invalidCredentials", message: "These credentials weren’t accepted."))
    #expect(ServerConnecting.explained(other, server: "NAS") as? RemoteError == other)
    #expect(ServerConnecting.explained(CancellationError(), server: "NAS") is CancellationError)
  }

  @Test func theFingerprintComesFromEitherCheck() {
    let fingerprint = "SHA256:uNiVztksCsDhcc0u9e8BrFJkxA3SVBtgPYdFqpBOwpg"
    let here: any Error = CloudError.unknownServer(host: "nas", fingerprint: fingerprint)
    let there: any Error = RemoteError.failed(RemoteFailure(code: "serverKeyChanged", message: "…", detail: fingerprint))
    let neither: any Error = RemoteError.forbidden
    #expect(here.fingerprintToCompare == fingerprint)
    #expect(there.fingerprintToCompare == fingerprint)
    #expect(neither.fingerprintToCompare == nil)
  }
}
