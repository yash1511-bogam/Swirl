import CloudStorage
import SwiftUI

/// A bar under a connection's files while Swirl knows of uploads that were begun there and never finished. The service
/// keeps their parts, and may charge for them, until they're removed. It opens their list, which "Unfinished Uploads…" in
/// the connection's menu opens too.
struct UnfinishedUploadsBar: View {
  @Environment(CloudStore.self) private var cloud
  let account: CloudAccount

  var body: some View {
    let list = cloud.unfinished, uploads = list.uploads(in: account.id)
    VStack(spacing: 0) {
      if !uploads.isEmpty {
        Divider()
        HStack(spacing: 10) {
          Image(systemName: "icloud.and.arrow.up").foregroundStyle(.orange).accessibilityHidden(true)
          VStack(alignment: .leading, spacing: 2) {
            Text("Unfinished uploads: \(uploads.count)").fontWeight(.medium)
            Text("Their parts take up space at the service until they’re removed.").font(.caption).foregroundStyle(.secondary)
          }
          Spacer(minLength: 0)
          Button("Review…") { list.review(account.id) }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 8)
        .accessibilityElement(children: .contain)
      }
    }
    .task(id: account.id) { list.remember(account.id) }
    .appSheet(isPresented: Binding(get: { list.reviewing == account.id }, set: { if !$0 { list.reviewing = nil } })) {
      UnfinishedUploadsSheet(account: account)
    }
  }
}

/// Every unfinished upload of a connection, each with how much the service keeps of it, and a way to remove it.
struct UnfinishedUploadsSheet: View {
  @Environment(CloudStore.self) private var cloud
  @Environment(\.dismiss) private var dismiss
  let account: CloudAccount
  /// One that another app began, which may still be on its way, waits for a yes.
  @State private var confirming: UnfinishedUpload?

  var body: some View {
    let list = cloud.unfinished, uploads = list.uploads(in: account.id), isLooking = list.looking.contains(account.id)
    VStack(alignment: .leading, spacing: 14) {
      Text("Unfinished Uploads").font(.title2.weight(.semibold)).accessibilityAddTraits(.isHeader)
      Text("Uploads that were begun in \(account.name) and never finished. The service keeps their parts, and may charge for them, until they’re removed.")
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
      if let problem = list.problems[account.id] { ProblemLabel(text: problem, isWarning: true) }
      if uploads.isEmpty {
        Group {
          if isLooking {
            ProgressView("Looking…")
          } else {
            ContentUnavailableView("Nothing Unfinished", systemImage: "checkmark.icloud", description: Text("Nothing that was begun is left there."))
          }
        }
        .frame(maxWidth: .infinity, minHeight: 160)
      } else {
        List(uploads) { row($0, isRemoving: list.removing.contains($0.id)) }
          .frame(minHeight: 200)
        if list.looks[account.id]?.isAsked == true, list.looks[account.id]?.isComplete == false {
          Text("The service has more than Swirl can show at once. Remove these, then look again.").font(.caption).foregroundStyle(.secondary)
        }
      }
      HStack {
        Button("Look Again") { list.look(in: account.id) }.disabled(isLooking)
        if isLooking, !uploads.isEmpty { ProgressView().controlSize(.small).accessibilityLabel("Looking…") }
        Spacer()
        if uploads.contains(where: \.isSwirls) { Button("Remove Swirl’s", role: .destructive) { list.removeSwirls(in: account.id) } }
        Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
      }
    }
    .padding(20)
    .frame(width: 560)
    .frame(minHeight: 320)
    .confirmationDialog(
      "Remove “\(confirming?.name ?? "")”?", isPresented: Binding(get: { confirming != nil }, set: { if !$0 { confirming = nil } }), presenting: confirming
    ) { upload in
      Button("Remove", role: .destructive) { list.remove(upload, in: account.id) }
      Button("Cancel", role: .cancel) {}
    } message: { _ in
      Text("Another app began it, and may still be sending it. Removing it stops that upload.")
    }
  }

  private func row(_ upload: UnfinishedUpload, isRemoving: Bool) -> some View {
    HStack(spacing: 10) {
      VStack(alignment: .leading, spacing: 3) {
        Text(upload.shownPath).lineLimit(1).truncationMode(.middle)
        Text(UnfinishedUploadWords.detail(upload)).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
      }
      Spacer(minLength: 0)
      if isRemoving {
        ProgressView().controlSize(.small).accessibilityLabel("Removing…")
      } else {
        Button("Remove") { if upload.isSwirls { cloud.unfinished.remove(upload, in: account.id) } else { confirming = upload } }
          .help("Removes what the service keeps of it.")
      }
    }
    .padding(.vertical, 2)
    .accessibilityElement(children: .contain)
  }
}

/// How an unfinished upload is described on the Mac and the iPhone.
enum UnfinishedUploadWords {
  static func detail(_ upload: UnfinishedUpload) -> String {
    var parts = [upload.isSwirls ? String(localized: "Started by Swirl") : String(localized: "Started by another app")]
    if let started = upload.started { parts.append(String(localized: "Begun \(started.formatted(date: .abbreviated, time: .shortened))")) }
    if let stored = upload.stored {
      parts.append(upload.isAtLeast ? String(localized: "At least \(Format.bytes(stored)) kept") : String(localized: "\(Format.bytes(stored)) kept"))
    }
    if let expires = upload.expires { parts.append(String(localized: "Removed by the service on \(expires.formatted(date: .abbreviated, time: .omitted))")) }
    return parts.joined(separator: " · ")
  }
}
