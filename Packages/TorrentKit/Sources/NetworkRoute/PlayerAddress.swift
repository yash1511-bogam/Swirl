import Foundation

extension LocalRelay {
  /// What a player may open for `url`. Files and servers on this device, such as the app's own for streaming, are opened as
  /// they are: they never leave it. An address on the web becomes one of the relay's player URLs for `kind`, which the relay loads
  /// the way the route says and closes when that changes. It waits while that way isn't ready, at most as long as the relay would,
  /// and throws when the kind is off, when the way doesn't come in time, or when the relay can't load the address.
  ///
  /// Android's players use the relay as their proxy instead (player/RoutedDataSource.kt), and keep their own TLS.
  public func playerAddress(for url: URL, kind: TrafficKind = .playback) async throws -> URL {
    if Self.isOnThisDevice(url) { return url }
    // Anything else, such as RTSP, would go around the relay.
    guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https", let host = Self.host(of: url) else {
      throw RouteError.badDestination
    }
    // Asked first, so that a player can say why it doesn't play instead of failing to load.
    _ = try await router.route(for: kind, host: host, transport: .tcp, waitingAtMost: waiting)
    guard let relayed = try await access(for: kind).playerURL(for: url) else { throw RouteError.badDestination }
    return relayed
  }

  /// Files, and addresses whose traffic never leaves this device.
  public static func isOnThisDevice(_ url: URL) -> Bool {
    if url.isFileURL { return true }
    return host(of: url)?.isLoopback ?? false
  }

  /// The host of a URL as the route knows it, without the brackets of an IPv6 address.
  static func host(of url: URL) -> RouteHost? {
    guard var text = url.host(), !text.isEmpty else { return nil }
    if text.hasPrefix("["), text.hasSuffix("]") { text = String(text.dropFirst().dropLast()) }
    return RouteHost(text)
  }
}
