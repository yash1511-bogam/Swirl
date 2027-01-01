import SwiftUI

/// Below an encrypted connection's folder: how many items there don't open with its passwords and settings, which the
/// browser leaves out. Without it, files that another password made would just seem to be missing.
struct UndecryptedNote: View {
  let count: Int

  var body: some View {
    Label {
      Text("Items that couldn’t be decrypted: \(count)")
    } icon: {
      Image(systemName: "eye.slash")
    }
    .font(.callout)
    .foregroundStyle(.secondary)
    .frame(maxWidth: .infinity, alignment: .leading)
    .padding(.horizontal, 12)
    .padding(.vertical, 6)
    .help("They aren’t encrypted with this connection’s passwords and settings, so they’re left out.")
    .accessibilityElement(children: .combine)
    .accessibilityHint("They aren’t encrypted with this connection’s passwords and settings, so they’re left out.")
  }
}
