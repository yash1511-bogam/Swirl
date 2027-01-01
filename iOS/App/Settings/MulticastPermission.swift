/// Whether this build may send and hear multicast on the local network, which Local Peer Discovery and UPnP's search for the
/// router need. iOS allows it only for apps that Apple gave `com.apple.developer.networking.multicast`, which only the owner
/// can ask for, and `SwirlApp.entitlements` doesn't have it. Without it, iOS drops what the app sends to
/// a group and delivers nothing from one, without an error the app could show.
enum MulticastPermission {
  /// Changes together with `SwirlApp.entitlements`; the Connection and Privacy pages say what can't work while it's false.
  static let isGranted = false
}
