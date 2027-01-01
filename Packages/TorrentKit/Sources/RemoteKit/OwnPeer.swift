import Foundation
import Synchronization

/// A device that hands a transfer to a server ("Send To") stays a peer of it until the server has the data, which needs the server to
/// connect to the device, mostly in the home network that both are in. A device that doesn't manage the server can't have it visit that
/// network (`internetOnly`, Rights.swift), so `torrent.addPeer` may name one address there without it: the device's own, the one its
/// connection comes from. Never the server itself or a loopback address, and never a port below 1024, which is some system service's.
extension RemoteMethods {
  static func namesItself(_ method: String, _ arguments: JSONValue, from caller: RemoteAddress?, own interfaces: [LocalNetwork.Interface]) -> Bool {
    guard method == "torrent.addPeer", let caller = caller?.bytes.map(LocalNetwork.unmapped), let host = arguments["host"]?.stringValue,
      let named = RemoteAddress.bytes(of: host).map(LocalNetwork.unmapped), named == caller, let port = arguments["port"]?.intValue,
      (1_024...65_535).contains(port)
    else { return false }
    let isLoopback = named.count == 4 ? named[0] == 127 : named == LocalNetwork.loopback
    guard !isLoopback, named.contains(where: { $0 != 0 }) else { return false }
    return !interfaces.contains { LocalNetwork.unmapped($0.address) == named }
  }
}

/// This device's address in the same network as a paired server, for a peer that's this device ("Send To"): most likely where its
/// connection there comes from, which the server lets a device name although it doesn't manage it (`RemoteMethods.namesItself`).
public enum OwnPeer {
  /// What Android's app says of the network it uses (`app.network`), since the engine doesn't read the addresses there itself
  /// (`LocalNetwork.interfaces`).
  static let reported = Mutex<[LocalNetwork.Interface]>([])

  /// This device's addresses in the network it uses now, as "address/prefix length", such as "192.168.1.20/24" or "fd00::20/64",
  /// the way Android's `LinkAddress` writes them. They replace those reported before; at most 32, and what isn't one is left out.
  public static func report(addresses: [String]) {
    let interfaces = addresses.prefix(32).compactMap(LocalNetwork.Interface.init(written:))
    reported.withLock { $0 = interfaces }
  }

  /// Nil when none of the server's addresses is in a network of this device's, such as for a server that's reached through a forwarded port.
  public static func address(toward endpoints: [RemoteEndpoint]) -> String? {
    address(toward: endpoints, interfaces: LocalNetwork.interfaces())
  }

  static func address(toward endpoints: [RemoteEndpoint], interfaces: [LocalNetwork.Interface]) -> String? {
    for endpoint in endpoints {
      guard case .address(let server) = endpoint, let target = server.bytes.map(LocalNetwork.unmapped) else { continue }
      for interface in interfaces {
        let own = LocalNetwork.unmapped(interface.address)
        guard own.count == target.count, own != target, !LocalNetwork.isLinkLocal(own), own != LocalNetwork.loopback, !(own.count == 4 && own[0] == 127)
        else { continue }
        let bits = LocalNetwork.prefixLength(interface.mask)
        // Tailscale gives each device an address of its own, without a network around it.
        let isNearby = (LocalNetwork.isVPN(own) && LocalNetwork.isVPN(target)) || (bits > 0 && bits < own.count * 8 && LocalNetwork.sharesPrefix(own, target, bits: bits))
        guard isNearby else { continue }
        return own.count == 4 ? own.map { String($0) }.joined(separator: ".") : LocalNetwork.text(ofIPv6: own)
      }
    }
    return nil
  }
}

extension LocalNetwork.Interface {
  /// An address with the length of its network's prefix, "192.168.1.20/24" or "fd00::20/64". Nil for anything else.
  init?(written text: String) {
    // An address with a zone, such as "fe80::1%wlan0", only means something on the device that has it. Apple's parser takes it.
    guard text.utf8.count <= 64, !text.contains("%"), let slash = text.lastIndex(of: "/"), let address = RemoteAddress.bytes(of: String(text[..<slash])),
      let bits = Int(text[text.index(after: slash)...]), (0...address.count * 8).contains(bits)
    else { return nil }
    let mask = (0..<address.count).map { index -> UInt8 in
      let left = bits - index * 8
      return left >= 8 ? 0xFF : left <= 0 ? 0 : UInt8(0xFF) << (8 - left)
    }
    self.init(address: address, mask: mask)
  }
}
