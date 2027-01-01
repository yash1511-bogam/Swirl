import CloudStorage
import SwiftUI

/// How sure it is that a file in the cloud arrived whole: "Checked", "Size matches" or "Not checked", with what that means.
struct VerificationLabel: View {
  let verification: CloudVerification

  init(_ verification: CloudVerification) { self.verification = verification }

  var body: some View {
    Label(verification.title, systemImage: symbol)
      .labelStyle(.titleAndIcon)
      .foregroundStyle(verification == .checked ? AnyShapeStyle(.green) : AnyShapeStyle(.secondary))
      .help(verification.explanation)
      .accessibilityElement(children: .ignore)
      .accessibilityLabel(verification.title)
      .accessibilityHint(verification.explanation)
  }

  private var symbol: String {
    switch verification {
    case .checked: "checkmark.seal.fill"
    case .sizeMatches: "equal.circle"
    case .notChecked: "questionmark.circle"
    }
  }
}

/// The files from this Mac that arrived in this connection, each with how sure it is that it arrived whole. Where the
/// service states no checksum, a file can be read back and compared.
struct FinishedUploadRows: View {
  @Environment(CloudUploads.self) private var uploads
  let account: UUID

  var body: some View {
    let done = uploads.done(in: account)
    if !done.isEmpty {
      HStack {
        Text("Uploaded Files").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
        Spacer()
        Button("Clear") { uploads.clearFinished(in: account) }.font(.caption).help("Removes these from the list. The files stay where they are.")
      }
      .buttonStyle(.borderless)
      ForEach(done) { item in
        HStack(spacing: 10) {
          VStack(alignment: .leading, spacing: 4) {
            Text(item.name).lineLimit(1).truncationMode(.middle)
            if let problem = uploads.comparisonProblems[item.id] {
              Text(problem).font(.caption).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
            } else {
              VerificationLabel(item.verification).font(.caption)
            }
          }
          Spacer(minLength: 0)
          if uploads.comparing.contains(item.id) {
            ProgressView().controlSize(.small).accessibilityLabel("Comparing")
          } else if uploads.canCompare(item) {
            Button("Compare") { uploads.compare(item.id) }
              .buttonStyle(.borderless)
              .help("Reads it back from the service and compares it with what was sent.")
          }
        }
        .accessibilityElement(children: .contain)
      }
    }
  }
}
