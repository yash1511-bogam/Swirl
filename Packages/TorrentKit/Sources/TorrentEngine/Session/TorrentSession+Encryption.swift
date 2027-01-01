import Foundation

/// The incoming side of Message Stream Encryption. A stranger's handshake takes a token of the session's
/// `HandshakeBudget` before anything is computed, and the torrent it names is found by comparing every torrent here in the same
/// time (`MSE.torrent(provenBy:among:)`). Outgoing ones take theirs in TorrentController+Connect.swift.
extension TorrentSession {
  nonisolated func answerEncrypted(_ channel: any PeerChannel, firstBytes: Data, allowPlaintext: Bool) async throws -> PeerTransport {
    let table = mseTable
    let (transport, _) = try await MSE.respond(
      channel: channel, firstBytes: firstBytes, allowPlaintext: allowPlaintext, budget: network.handshakes,
      lookup: { proof in MSE.torrent(provenBy: proof, among: table.withLock { $0 }) })
    return transport
  }
}
