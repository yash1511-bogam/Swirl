import CloudStorage
import SwiftUI

/// The step before Swirl trusts an SFTP server's key: what it means, the key's fingerprint, and a field for the one the
/// server's owner gave, which is compared while it's typed. Swirl compares it once more with the server's keys when the
/// person trusts it, also with an MD5 fingerprint or one of another of its keys.
struct ServerKeyCheck: View {
  /// What the problem says, which ends with the fingerprint.
  let text: String
  let fingerprint: String
  @Binding var typed: String

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      ProblemLabel(text: text.replacing(fingerprint, with: "").trimmingCharacters(in: .whitespaces), isWarning: true)
      // In one line, because a hyphen where it breaks would look like a part of it.
      Text(verbatim: fingerprint)
        .font(.callout.monospaced().weight(.medium))
        .lineLimit(1)
        .minimumScaleFactor(0.5)
        .textSelection(.enabled)
        .accessibilityLabel(Text("Fingerprint of the server’s key"))
        .accessibilityValue(Text(verbatim: fingerprint))
      TextField("Fingerprint you were given", text: $typed, prompt: Text("Paste or type it to compare"))
        .textFieldStyle(.roundedBorder)
        .font(.callout.monospaced())
        .autocorrectionDisabled()
      if let isSame = ServerKey.isSame(fingerprint, as: typed) {
        Label(isSame ? "Same fingerprint" : "Not the same fingerprint", systemImage: isSame ? "checkmark.seal.fill" : "xmark.octagon.fill")
          .foregroundStyle(isSame ? .green : .red)
          .font(.callout)
      }
    }
  }
}
