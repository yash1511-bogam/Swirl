import CloudStorage
import SwiftUI

/// Encrypting files on this Mac before they're uploaded, in rclone's format, as rows of a connection's form.
struct EncryptionRows: View {
  @Binding var draft: EncryptionDraft
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  var body: some View {
    LabeledContent("Encryption") {
      Toggle("Encrypt files before uploading", isOn: $draft.isOn.animation(reduceMotion ? nil : .default))
    }
    if draft.isOn {
      // The same dots for every length, so they give nothing away.
      let kept = draft.hasSavedPassword ? Text(verbatim: "••••••••••••") : nil
      SecureField("Password", text: $draft.password, prompt: kept)
      if !draft.password.isEmpty || !draft.hasSavedPassword {
        SecureField("Repeat Password", text: $draft.repeated)
      }
      SecureField("Second Password", text: $draft.salt, prompt: kept ?? Text("Optional"))
        .help(Text("rclone’s second password, its salt. Leave it empty if you didn’t set one."))
      Picker("Names", selection: $draft.names) {
        ForEach(CloudEncryption.Names.allCases) { Text($0.title).tag($0) }
      }
      if draft.names != .off {
        LabeledContent("Folder Names") { Toggle("Encrypt folder names too", isOn: $draft.encryptsFolderNames) }
      }
      if draft.names == .standard {
        Picker("Name Encoding", selection: $draft.encoding) {
          ForEach(CloudEncryption.Encoding.allCases) { Text($0.title).tag($0) }
        }
      }
      TextField("Encrypted Folder", text: $draft.folder, prompt: Text("Top folder"))
        .autocorrectionDisabled()
      LabeledContent {
        VStack(alignment: .leading, spacing: 6) {
          if let problem = draft.problem {
            ProblemLabel(text: problem)
          } else if draft.changesHowFilesAreRead {
            ProblemLabel(text: EncryptionDraft.changeWarning, isWarning: true)
          }
          Text(draft.names.explanation)
          Label(EncryptionDraft.warning, systemImage: "key.fill")
          Text(EncryptionDraft.visibility)
        }
        .font(.callout)
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
      } label: {
        EmptyView()
      }
    }
  }
}
