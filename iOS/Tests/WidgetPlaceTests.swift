import Testing
import WidgetKit
@testable import Swirl

/// What a widget's buttons may do, by the place it shows. With WidgetKit's code, so it runs with the app in the simulator.
struct WidgetPlaceTests {
  private func server(_ rights: String, hasEnded: Bool = false) -> SharedServers.Server {
    SharedServers.Server(id: String(repeating: "ab", count: 32), name: "NAS", rights: rights, isConnected: true, hasEnded: hasEnded)
  }

  @Test func controlsForAServerNeedTheAppToTakeOrders() {
    var place = WidgetPlace(server: server("manage"))
    #expect(place.mayControl)
    #expect(place.mayManage)
    place.takesOrders = false
    // What's added waits for the app; a pause or a change would be done by nobody.
    #expect(place.mayAdd)
    #expect(!place.mayControl)
    #expect(!place.mayManage)
    // The rights still count while the app takes orders.
    #expect(!WidgetPlace(server: server("add")).mayControl)
    // This device's own controls don't need a server's answer.
    let device = WidgetPlace(server: nil, takesOrders: false)
    #expect(device.mayAdd && device.mayControl && device.mayManage)
  }
}
