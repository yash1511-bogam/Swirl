import CloudStorage
import SwiftUI

/// How sure it is that a file in the cloud arrived whole: "Checked", "Size matches" or "Not checked", with what that means.
struct VerificationBadge: View {
  let verification: CloudVerification

  init(_ verification: CloudVerification) { self.verification = verification }

  var body: some View {
    Label(verification.title, systemImage: symbol)
      .font(.caption)
      .foregroundStyle(verification == .checked ? AnyShapeStyle(.green) : AnyShapeStyle(.secondary))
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

/// The files from this device that arrived in a connection, each with how sure it is that it arrived whole. Where the
/// service states no checksum, a file can be read back and compared.
struct FinishedUploadsCard: View {
  @Environment(CloudUploads.self) private var uploads
  let account: UUID

  var body: some View {
    let done = uploads.done(in: account)
    if !done.isEmpty {
      InfoCard(title: "Uploaded Files") {
        ForEach(done) { row($0) }
        Button { uploads.clearFinished(in: account) } label: {
          Text("Clear").frame(maxWidth: .infinity, alignment: .leading).contentShape(.rect)
        }
        .accessibilityHint("Removes these from the list. The files stay where they are.")
      }
      .padding(.bottom, 12)
    }
  }

  private func row(_ item: CloudUploads.Finished) -> some View {
    HStack(spacing: 8) {
      VStack(alignment: .leading, spacing: 4) {
        Text(item.name).font(.subheadline).lineLimit(1).truncationMode(.middle)
        if let problem = uploads.comparisonProblems[item.id] {
          Text(problem).font(.caption).foregroundStyle(.red)
        } else {
          VerificationBadge(item.verification)
        }
      }
      Spacer(minLength: 0)
      if uploads.comparing.contains(item.id) {
        ProgressView().accessibilityLabel("Comparing")
      } else if uploads.canCompare(item) {
        Button("Compare") { uploads.compare(item.id) }
          .font(.subheadline.weight(.medium))
          .frame(minHeight: Metrics.touch)
          .accessibilityHint("Reads it back from the service and compares it with what was sent.")
      }
    }
    .accessibilityElement(children: .contain)
  }
}
