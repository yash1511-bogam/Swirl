import SwiftUI
import TorrentEngine

/// The switch for super seeding in a transfer's menus, for what's complete and kept on this Mac. It's on while the
/// transfer super seeds whenever it's the only seed: by the person's choice, or by the rule on the Queue page.
struct SuperSeedingToggle: View {
  @Environment(TorrentStore.self) private var store
  let ids: [TorrentID]

  var body: some View {
    if store.canSuperSeed(ids) {
      Toggle("Super Seeding", isOn: Binding(get: { store.superSeeds(ids) }, set: { store.setSuperSeeding(ids, $0) }))
    }
  }
}

/// Partial seeds and super seeding beside the count of peers and seeds.
struct SeedingNote: View {
  let torrent: TorrentSnapshot
  let peers: [PeerSnapshot]

  var body: some View {
    let partial = peers.count(where: \.isPartialSeed)
    if partial > 0 { Text("Partial seeds: \(partial)") }
    if torrent.isSuperSeeding { Text("Super seeding now") }
  }
}
