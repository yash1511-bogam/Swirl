import Foundation

/// This device and the networks around it, which a paired device that doesn't manage the server can't have it visit: what
/// such a device names has to be on the internet (Docs/REMOTE.md, "Rights"). The ranges are those DownloadKit keeps links from
/// elsewhere away from (`NumericAddress.isPublic`): loopback, private, link-local, shared (CGNAT), unique local, and IPv4 inside
/// IPv6 as that IPv4 address. The device's own addresses count too, also a public one.
///
/// `check(host:for:router:)` answers early, before anything is added. What holds is where connections really go, also after
/// redirects and name lookups: the relay checks that for the media tools (`LocalRelay.access(for:keepingToTheInternet:)`), and the
/// engine for trackers and peers.
public enum Nearby {
  /// Names that only a local network has, besides those `RouteHost.isLocalNetwork` knows, as DownloadKit's list has them.
  static let localEndings = [".localhost", ".intranet", ".corp", ".private"]

  /// Whether an address is this device or somewhere near it rather than on the internet.
  /// - Parameter own: This device's own addresses.
  public static func isNearby(_ address: NumericAddress, own: [NumericAddress] = []) -> Bool {
    !address.isPublic || own.contains(address)
  }

  /// This device's addresses, on every interface the router knows of.
  public static func ownAddresses(_ router: NetworkRouter = .shared) -> [NumericAddress] { router.interfaces.flatMap(\.addresses) }

  /// Whether a host in numbers is somewhere on the internet. A name, which could lead anywhere by the time it's connected to,
  /// is none: this is for addresses that are connected to as they are, such as peers.
  public static func isOnTheInternet(numeric host: String, own: [NumericAddress] = []) -> Bool {
    guard let address = NumericAddress(host) else { return false }
    return !isNearby(address, own: own)
  }

  /// Whether a name is one that only a local network or this device has, such as `nas`, `printer.local` or `x.localhost`.
  public static func isLocalName(_ name: String) -> Bool {
    guard let host = RouteHost(name), case .name(let text) = host else { return false }
    return host.isLoopback || host.isLocalNetwork || text == "localhost" || localEndings.contains { text.hasSuffix($0) }
  }

  /// Refuses a host that someone without the right to manage named, before anything is sent: an address in numbers that's
  /// nearby, a name that only a local network has, a name the system would read as a number of its own (`127.1`, `0x7f.1`),
  /// and a name with an address nearby among those it has now, looked up the route's way for `kind`. A name that can't be
  /// looked up now, or that a proxy looks up, isn't refused here: where its connection goes is checked when it's made.
  /// - Throws: `RouteError.localDestination`, or `RouteError.badDestination` for what's no host at all.
  public static func check(host text: String, for kind: TrafficKind, router: NetworkRouter = .shared) async throws {
    var text = text
    if text.hasPrefix("["), text.hasSuffix("]") { text = String(text.dropFirst().dropLast()) }
    guard let host = RouteHost(text) else { throw RouteError.badDestination }
    let own = ownAddresses(router)
    switch host {
    case .address(let address):
      if isNearby(address, own: own) || text.contains("%") { throw RouteError.localDestination }
    case .name(let name):
      if isLocalName(name) { throw RouteError.localDestination }
      if looksNumeric(name) { throw RouteError.badDestination }
      guard case .addresses(let found)? = try? await router.resolve(name, for: kind, transport: .tcp, waitingAtMost: .seconds(10)) else { return }
      // The system may take any of them, so one nearby is enough to refuse the name.
      if found.prefix(64).contains(where: { isNearby($0, own: own) }) { throw RouteError.localDestination }
    }
  }

  /// The same for the host of an address, which has to be a web address (HTTP or HTTPS) or, with `udp`, a UDP tracker's.
  public static func check(_ url: URL, for kind: TrafficKind, allowsUDP: Bool = false, router: NetworkRouter = .shared) async throws {
    guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" || (allowsUDP && scheme == "udp"),
      let host = url.host(percentEncoded: false), !host.isEmpty, host.utf8.count <= 253
    else { throw RouteError.badDestination }
    try await check(host: host, for: kind, router: router)
  }

  /// Whether a name's last part is a number, so that the system would read all of it as an address in a form of its own, or
  /// refuse it: no name on the internet ends in a number.
  static func looksNumeric(_ name: String) -> Bool {
    guard let last = name.split(separator: ".", omittingEmptySubsequences: false).last, !last.isEmpty else { return false }
    if last.hasPrefix("0x") { return last.dropFirst(2).allSatisfy(\.isHexDigit) }
    return last.allSatisfy { $0.isASCII && $0.isNumber }
  }
}
