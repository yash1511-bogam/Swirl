import Foundation
import Testing
@testable import TorrentEngine

/// When the device goes straight to another network, such as from Wi-Fi to mobile data, the session tells the apps, whose
/// web downloads and cloud uploads start again at once what went over the old one, the way they do when the network
/// comes back. DownloadKit's side of it is in DownloadKitTests' EngineTests.
@Suite("A change of network", .serialized, .timeLimit(.minutes(1)))
struct NetworkMoveTests {
  private let workspace = LoopbackTransferTests.Workspace()

  @Test func theAppsHearWhenTheDeviceMovesToAnotherNetwork() async throws {
    defer { workspace.cleanup() }
    try FileManager.default.createDirectory(at: workspace.leechDirectory, withIntermediateDirectories: true)
    let session = workspace.session("moving", directory: workspace.leechDirectory, encryption: .disabled)
    await session.start()
    let events = session.events
    let heard = Task {
      var found: [String] = []
      for await event in events {
        switch event {
        case .networkMoved: found.append("moved")
        case .networkRestored: found.append("restored")
        default: continue
        }
      }
      return found
    }
    var wifi = NetworkState()
    wifi.outgoing = [.ipv4: "192.168.1.20"]
    wifi.gateways = ["192.168.1.1"]
    var mobile = NetworkState()
    mobile.isExpensive = true
    mobile.outgoing = [.ipv4: "10.64.0.7"]
    mobile.gateways = ["10.64.0.1"]
    var offline = NetworkState()
    offline.isAvailable = false
    // Straight from Wi-Fi to mobile data, without a moment offline in between: before, only torrents heard of it.
    await session.networkChanged(NetworkChange(cause: .device, old: wifi, new: mobile))
    // The same addresses again is no move.
    await session.networkChanged(NetworkChange(cause: .device, old: mobile, new: mobile))
    // Offline, and back on Wi-Fi.
    await session.networkChanged(NetworkChange(cause: .device, old: mobile, new: offline))
    await session.networkChanged(NetworkChange(cause: .device, old: offline, new: wifi))
    // Shutting down ends the events, so this waits no longer than that.
    await session.shutdown()
    #expect(await heard.value == ["moved", "restored"])
  }
}
