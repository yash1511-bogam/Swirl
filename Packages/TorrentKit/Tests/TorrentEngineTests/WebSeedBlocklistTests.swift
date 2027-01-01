import DownloadKit
import Foundation
import Testing

@testable import TorrentEngine

/// Blocklists apply to web seeds as they do to trackers, once they're asked to: every address a web seed's name
/// leads to, or that's written in numbers, before every request and after every redirect (RefusedAddressTests).
extension AddressFilterTests {
  @Test func webSeedsAreCheckedLikeTrackersWhenAskedTo() async throws {
    let (filter, id) = try await makeFilter(with: "8.8.8.0/24\n", appliesToServers: true)
    defer { Task { await filter.stop() } }
    #expect(filter.refusal(forServerAddress: "8.8.8.8") == AddressFilter.listedMessage)
    #expect(filter.refusal(forServerAddress: "9.9.9.9") == nil)
    #expect(filter.refusal(forServerAddress: "not an address") == nil)
    // The home network and this device are never on a list.
    #expect(filter.refusal(forServerAddress: "127.0.0.1") == nil)
    // The web seeds' network asks the filter first, whatever the network underneath says.
    let network = BlocklistedNetwork(inner: PlainNetwork(), filter: filter)
    #expect(network.refusal(of: "8.8.8.8") == AddressFilter.listedMessage)
    #expect(network.refusal(of: "9.9.9.9") == nil)
    // Without the setting, servers aren't checked.
    filter.apply(BlocklistSettings(lists: [BlocklistSource(id: id, name: "Test")], appliesToServers: false))
    await filter.settled()
    #expect(network.refusal(of: "8.8.8.8") == nil)
  }
}

/// A network that leaves names to someone else, as a proxy does.
private struct PlainNetwork: DownloadNetwork {
  func makeSession(configuration: @escaping @Sendable () -> URLSessionConfiguration, delegate: any URLSessionDelegate & Sendable) -> any DownloadSession {
    FixedDownloadSession(URLSession(configuration: configuration(), delegate: delegate, delegateQueue: nil))
  }
  func addresses(of host: String) async throws -> [String]? { nil }
  var connectsDirectly: Bool { false }
}
