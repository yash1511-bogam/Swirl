import SwiftUI
import TorrentEngine

/// The web seeds of a transfer, below its trackers: web servers with the torrent's files, each with its state and speed,
/// to add, remove and turn off, alone or all of them.
struct WebSeedsPart: View {
  @Environment(TorrentStore.self) private var store
  @Environment(Navigator.self) private var navigator
  let torrent: TorrentSnapshot
  let seeds: [WebSeedStatus]
  let isOff: Bool
  @State private var isAdding = false
  @State private var address = ""
  @State private var problem: String?

  var body: some View {
    VStack(spacing: 8) {
      HStack {
        // A web seed is an address for the server to visit, which only a device that manages it may give it.
        Button("Add Web Seed", systemImage: "plus") { isAdding = true }
          .disabled(torrent.isPrivate || !(store.remote?.allows("torrent.addWebSeed") ?? true))
        Spacer()
        Toggle("Use Web Seeds", isOn: Binding(get: { !isOff }, set: { store.setWebSeedsEnabled(torrent.id, enabled: $0) }))
          .fixedSize()
          .disabled(!store.canControlShown)
      }
      .partHeader()
      if seeds.isEmpty {
        Text(torrent.isPrivate ? WebSeedError.privateTorrent.localizedDescription : String(localized: "No web seeds. A web seed is a web server that has this torrent’s files."))
          .font(.footnote)
          .foregroundStyle(.secondary)
          .frame(maxWidth: .infinity, alignment: .leading)
      } else {
        LazyVStack(spacing: 0) {
          ForEach(seeds) { seed in
            row(seed)
            if seed.id != seeds.last?.id { Divider().padding(.leading, 40) }
          }
        }
        .card(radius: 20)
        .clipShape(.rect(cornerRadius: 20))
      }
    }
    .alert("Add Web Seed", isPresented: $isAdding) {
      TextField("Add Web Seed", text: $address, prompt: Text(verbatim: "https://example.org/files/")).keyboardType(.URL).textInputAutocapitalization(.never)
      Button("Add", action: add)
      Button("Cancel", role: .cancel) {}
    } message: {
      Text("A web server that has this torrent’s files.")
    }
    .alert("Couldn’t Add the Web Seed", isPresented: Binding(get: { problem != nil }, set: { if !$0 { problem = nil } })) {
      Button("OK", role: .cancel) {}
    } message: {
      Text(problem ?? "")
    }
  }

  private func row(_ seed: WebSeedStatus) -> some View {
    HStack(alignment: .firstTextBaseline, spacing: 12) {
      Circle().fill(color(seed.state)).frame(width: 10, height: 10).accessibilityHidden(true)
      VStack(alignment: .leading, spacing: 4) {
        Text(seed.host).font(.subheadline.weight(.medium)).lineLimit(1)
        Text(seed.summary).font(.caption)
          .foregroundStyle(seed.state == .failed ? AnyShapeStyle(.red) : AnyShapeStyle(.secondary)).lineLimit(5)
      }
      Spacer(minLength: 0)
    }
    .padding(.horizontal, 16)
    .padding(.vertical, 12)
    .frame(maxWidth: .infinity, minHeight: Metrics.touch, alignment: .leading)
    .background(Color.cardFill)
    .accessibilityElement(children: .combine)
    .contextMenu {
      Button("Copy URL", systemImage: "link") {
        UIPasteboard.general.string = seed.url
        Haptics.play(.success)
        navigator.say(String(localized: "Copied"), symbol: "document.on.document")
      }
      if store.canControlShown {
        if seed.isEnabled {
          Button("Turn Off", systemImage: "pause.circle") { store.setWebSeedEnabled(torrent.id, url: seed.url, enabled: false) }
        } else {
          Button("Turn On", systemImage: "play.circle") { store.setWebSeedEnabled(torrent.id, url: seed.url, enabled: true) }
        }
        Button("Remove Web Seed", systemImage: "trash", role: .destructive) { store.removeWebSeed(torrent.id, url: seed.url) }
      }
    }
  }

  private func add() {
    let url = address.trimmingCharacters(in: .whitespaces)
    guard !url.isEmpty else { return }
    let id = torrent.id
    address = ""
    Task {
      do {
        try await store.addWebSeed(id, url: url)
        Haptics.play(.success)
      } catch {
        Haptics.play(.failure)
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
