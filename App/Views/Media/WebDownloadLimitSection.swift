import DownloadKit
import SwiftUI

/// A web download's own speed limit in its details, besides the limits for everything, in kilobytes per second as a
/// transfer's in the inspector. While a paired server is shown it's the server's: it takes it from a device that may control
/// its downloads, and this one shows it without letting it change.
struct WebDownloadLimitSection: View {
  @Environment(WebDownloadStore.self) private var web
  let download: WebDownload
  @State private var draft: WebLimitDraft

  init(download: WebDownload) {
    self.download = download
    _draft = State(initialValue: WebLimitDraft(download.status.speedLimit))
  }

  var body: some View {
    Section {
      Toggle("Limit Download Speed", isOn: $draft.isOn)
      if draft.isOn {
        TextField("Download Limit", value: $draft.kilobytes, format: .number)
          .textFieldStyle(.roundedBorder)
          .overlay(alignment: .trailing) { Text("KB/s").foregroundStyle(.secondary).padding(.trailing, 6) }
      }
    } header: {
      Text("Speed Limits")
    } footer: {
      VStack(alignment: .leading, spacing: 4) {
        Text("Only for this download. The limits for all transfers apply as well.")
        if !mayChange { Text("Changing it from here needs the right to control on the server.") }
      }
      .foregroundStyle(.secondary)
    }
    .disabled(!mayChange)
    .onChange(of: draft.limit) { apply() }
    .onChange(of: download.status.speedLimit) { _, limit in draft.follow(limit) }
    .onChange(of: download.id) { draft.show(download.status.speedLimit) }
  }

  /// Always for this Mac's own, and for a server's with the right to control them there.
  private var mayChange: Bool { web.server?.link.allows("web.setSpeedLimit") ?? true }

  private func apply() {
    guard mayChange, draft.needsAsking(download.status.speedLimit) else { return }
    web.setSpeedLimit(draft.limit, for: download.id)
  }
}
