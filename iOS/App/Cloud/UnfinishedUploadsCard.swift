import CloudStorage
import SwiftUI

/// Uploads that were begun in a connection and never finished. The service keeps their parts, and may charge for them,
/// until they're removed. Shown while Swirl knows of some, and once "Unfinished Uploads…" in the menu asked the service.
struct UnfinishedUploadsCard: View {
  @Environment(CloudStore.self) private var cloud
  let account: UUID
  /// One that another app began, which may still be on its way, waits for a yes.
  @State private var confirming: UnfinishedUpload?

  var body: some View {
    let list = cloud.unfinished, uploads = list.uploads(in: account)
    let isLooking = list.looking.contains(account), isOpen = list.reviewing == account, problem = list.problems[account]
    VStack(spacing: 0) {
      if !uploads.isEmpty || isOpen || isLooking || problem != nil {
        InfoCard(title: "Unfinished Uploads") {
          Text("The service keeps their parts, and may charge for them, until they’re removed.")
            .font(.footnote)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
          if let problem { Text(problem).font(.footnote).foregroundStyle(.red).frame(maxWidth: .infinity, alignment: .leading) }
          ForEach(uploads) { row($0, isRemoving: list.removing.contains($0.id)) }
          if uploads.isEmpty, !isLooking, problem == nil {
            Text("Nothing that was begun is left there.").font(.subheadline).frame(maxWidth: .infinity, alignment: .leading)
          }
          HStack(spacing: 16) {
            Button(isLooking ? "Looking…" : "Look Again") { list.look(in: account) }
              .disabled(isLooking)
              .frame(minHeight: Metrics.touch)
            Spacer(minLength: 0)
            if uploads.contains(where: \.isSwirls) {
              Button("Remove Swirl’s", role: .destructive) { list.removeSwirls(in: account) }.frame(minHeight: Metrics.touch)
            }
            if isOpen { Button("Done") { list.reviewing = nil }.frame(minHeight: Metrics.touch) }
          }
          .font(.subheadline.weight(.medium))
        }
        .padding(.bottom, 12)
      }
    }
    .task(id: account) { list.remember(account) }
    .confirmationDialog(
      "Remove “\(confirming?.name ?? "")”?", isPresented: Binding(get: { confirming != nil }, set: { if !$0 { confirming = nil } }), titleVisibility: .visible,
      presenting: confirming
    ) { upload in
      Button("Remove", role: .destructive) { list.remove(upload, in: account) }
      Button("Cancel", role: .cancel) {}
    } message: { _ in
      Text("Another app began it, and may still be sending it. Removing it stops that upload.")
    }
  }

  private func row(_ upload: UnfinishedUpload, isRemoving: Bool) -> some View {
    HStack(spacing: 8) {
      VStack(alignment: .leading, spacing: 4) {
        Text(upload.shownPath).font(.subheadline).lineLimit(2).truncationMode(.middle)
        Text(Self.detail(upload)).font(.caption).foregroundStyle(.secondary)
      }
      Spacer(minLength: 0)
      if isRemoving {
        ProgressView().accessibilityLabel("Removing…")
      } else {
        Button("Remove") { if upload.isSwirls { cloud.unfinished.remove(upload, in: account) } else { confirming = upload } }
          .font(.subheadline.weight(.medium))
          .frame(minHeight: Metrics.touch)
          .accessibilityHint("Removes what the service keeps of it.")
      }
    }
    .accessibilityElement(children: .contain)
  }

  private static func detail(_ upload: UnfinishedUpload) -> String {
    var parts = [upload.isSwirls ? String(localized: "Started by Swirl") : String(localized: "Started by another app")]
    if let started = upload.started { parts.append(String(localized: "Begun \(started.formatted(date: .abbreviated, time: .shortened))")) }
    if let stored = upload.stored {
      parts.append(upload.isAtLeast ? String(localized: "At least \(Format.bytes(stored)) kept") : String(localized: "\(Format.bytes(stored)) kept"))
    }
    if let expires = upload.expires { parts.append(String(localized: "Removed by the service on \(expires.formatted(date: .abbreviated, time: .omitted))")) }
    return parts.joined(separator: " · ")
  }
}
