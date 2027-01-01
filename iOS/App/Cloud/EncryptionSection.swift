import CloudStorage
import SwiftUI

/// Encrypting files on this device before they're uploaded, in rclone's format, as a section of a connection's form.
struct EncryptionSection: View {
  @Binding var draft: EncryptionDraft

  var body: some View {
    Section {
      Toggle("Encrypt files before uploading", isOn: $draft.isOn.animation())
      if draft.isOn {
        // The same dots for every length, so they give nothing away.
        let kept = draft.hasSavedPassword ? Text(verbatim: "••••••••••••") : nil
        LabeledContent("Password") {
          SecureField("Password", text: $draft.password, prompt: kept).multilineTextAlignment(.trailing)
        }
        if !draft.password.isEmpty || !draft.hasSavedPassword {
          LabeledContent("Repeat Password") {
            SecureField("Repeat Password", text: $draft.repeated).multilineTextAlignment(.trailing)
          }
        }
        LabeledContent("Second Password") {
          SecureField("Second Password", text: $draft.salt, prompt: kept ?? Text("Optional")).multilineTextAlignment(.trailing)
        }
        .accessibilityHint(Text("rclone’s second password, its salt. Leave it empty if you didn’t set one."))
        Picker("Names", selection: $draft.names) {
          ForEach(CloudEncryption.Names.allCases) { Text($0.title).tag($0) }
        }
        if draft.names != .off { Toggle("Encrypt folder names too", isOn: $draft.encryptsFolderNames) }
        if draft.names == .standard {
          Picker("Name Encoding", selection: $draft.encoding) {
            ForEach(CloudEncryption.Encoding.allCases) { Text($0.title).tag($0) }
          }
        }
        LabeledContent("Encrypted Folder") {
          TextField("Encrypted Folder", text: $draft.folder, prompt: Text("Top folder"))
            .multilineTextAlignment(.trailing)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
        }
      }
    } header: {
      Text("Encryption")
    } footer: {
      if draft.isOn {
        VStack(alignment: .leading, spacing: 6) {
          if let problem = draft.problem {
            Label(problem, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red)
          } else if draft.changesHowFilesAreRead {
            Label(EncryptionDraft.changeWarning, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
          }
          Text(draft.names.explanation)
          Label(EncryptionDraft.warning, systemImage: "key.fill")
          Text(EncryptionDraft.visibility)
        }
      }
    }
    .listRowBackground(Color.cardFill)
  }
}
