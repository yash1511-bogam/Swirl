import AppKit
import SwiftUI
import TorrentEngine

/// The web seeds of a transfer, below its trackers: web servers with the torrent's files, each with its state and speed,
/// to add, remove and turn off, alone or all of them.
struct WebSeedsSection: View {
  @Environment(TorrentStore.self) private var store
  let torrent: TorrentSnapshot
  let seeds: [WebSeedStatus]
  let isOff: Bool
  @State private var newSeed = ""
  @State private var problem: String?

  var body: some View {
    // A server's transfers that this device may only look at get no controls that change them, and adding a web seed names an
    // address for the server to visit, which needs the right to manage it.
    let canControl = store.canControlShown
    let canAdd = store.canAddWebSeedShown && !torrent.isPrivate
    VStack(alignment: .leading, spacing: 6) {
      HStack {
        Text("Web Seeds")
          .font(.headline)
          .accessibilityAddTraits(.isHeader)
        Spacer()
        Toggle(
          "Use Web Seeds",
          isOn: Binding(get: { !isOff }, set: { store.setWebSeedsEnabled(torrent.id, enabled: $0) })
        )
        .toggleStyle(.switch)
        .controlSize(.small)
        .disabled(!canControl)
        .help("Load this torrent’s files from web servers too")
      }
      if seeds.isEmpty {
        Text("No web seeds. A web seed is a web server that has this torrent’s files.")
          .font(.caption)
          .foregroundStyle(.secondary)
      } else {
        ForEach(seeds) { seed in
          row(seed)
        }
      }
      HStack(spacing: 8) {
        TextField("Add Web Seed", text: $newSeed, prompt: Text(verbatim: "https://example.org/files/"))
          .textFieldStyle(.roundedBorder)
          .onSubmit(add)
          .disabled(!canAdd)
        Button("Add", action: add)
          .disabled(!canAdd || newSeed.trimmingCharacters(in: .whitespaces).isEmpty)
          .help(store.canAddWebSeedShown ? Text(verbatim: "") : Text("This device may not do that on the server."))
      }
      if let problem = problem ?? (torrent.isPrivate ? WebSeedError.privateTorrent.localizedDescription : nil) {
        Text(problem)
          .font(.caption)
          .foregroundStyle(self.problem == nil ? Color.secondary : Color.red)
      }
    }
    .padding(.horizontal, 16)
    .padding(.vertical, 10)
  }

  private func row(_ seed: WebSeedStatus) -> some View {
    HStack(alignment: .firstTextBaseline, spacing: 6) {
      Circle()
        .fill(color(seed.state))
        .frame(width: 7, height: 7)
        .accessibilityHidden(true)
      VStack(alignment: .leading, spacing: 2) {
        Text(seed.host)
          .lineLimit(1)
        Text(seed.summary)
          .font(.caption)
          .foregroundStyle(seed.state == .failed ? .red : .secondary)
          .lineLimit(3)
      }
      Spacer()
    }
    .help(seed.url)
    .accessibilityElement(children: .combine)
    .contextMenu {
      Button("Copy URL") {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(seed.url, forType: .string)
      }
      if store.canControlShown {
        if seed.isEnabled {
          Button("Turn Off") { store.setWebSeedEnabled(torrent.id, url: seed.url, enabled: false) }
        } else {
          Button("Turn On") { store.setWebSeedEnabled(torrent.id, url: seed.url, enabled: true) }
        }
        Button("Remove Web Seed", role: .destructive) { store.removeWebSeed(torrent.id, url: seed.url) }
      }
    }
  }

  private func add() {
    let url = newSeed.trimmingCharacters(in: .whitespaces)
    guard !url.isEmpty, store.canAddWebSeedShown, !torrent.isPrivate else { return }
    let id = torrent.id
    Task {
      do {
        try await store.addWebSeed(id, url: url)
        newSeed = ""
        problem = nil
      } catch {
        problem = error.localizedDescription
      }
    }
  }

  private func color(_ state: WebSeedStatus.State) -> Color {
    switch state {
    case .downloading: .green
    case .connecting, .waiting: .yellow
    case .failed: .red
    case .off, .idle: .secondary
    }
  }
}
