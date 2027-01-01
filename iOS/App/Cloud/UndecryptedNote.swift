import SwiftUI

/// Below an encrypted connection's folder: how many items there don't open with its passwords and settings, which the
/// browser leaves out. Without it, files that another password made would just seem to be missing.
struct UndecryptedNote: View {
  let count: Int

  var body: some View {
    HStack(alignment: .firstTextBaseline, spacing: 8) {
      Image(systemName: "eye.slash").accessibilityHidden(true)
      VStack(alignment: .leading, spacing: 2) {
        Text("Items that couldn’t be decrypted: \(count)").fontWeight(.medium)
        Text("They aren’t encrypted with this connection’s passwords and settings, so they’re left out.")
      }
    }
    .font(.footnote)
    .foregroundStyle(.secondary)
    .frame(maxWidth: .infinity, alignment: .leading)
    .padding(.horizontal, 4)
    .padding(.vertical, 8)
    .accessibilityElement(children: .combine)
  }
}
