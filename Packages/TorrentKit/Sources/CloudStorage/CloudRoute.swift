import Foundation
import NetworkRoute

// Cloud traffic follows the route like everything else: `.cloud` for the services' web addresses, `.sftp` and `.ftp`
// for servers. These are the parts that SFTP and FTP share.

extension CloudError {
  /// What a connection that went the route's way ran into, in the words the cloud pages use: the route's own when the privacy
  /// settings were why, and the usual ones otherwise.
  static func from(route error: any Error, host: String) -> any Error {
    if let problem = error as? ProxyError { return from(route: RouteError.proxy(problem), host: host) }
    guard let failure = error as? RouteError else { return error }
    switch failure {
    case .off(let why): return CloudError.route(why.description, waits: false)
    case .notReady(let why): return CloudError.route(why.description, waits: true)
    // The interface or the relay may be there again in a moment.
    case .cantBind, .relayUnavailable: return CloudError.route(failure.localizedDescription, waits: true)
    case .proxy(let problem):
      switch problem {
      case .destinationRefused: return CloudError.refused(host)
      case .destinationUnreachable: return CloudError.hostNotFound(host)
      case .timedOut: return CloudError.timedOut
      // A proxy that's away or hung up may be back soon. A wrong password or a refusal stays until someone changes it.
      case .unreachable, .vanished: return CloudError.route(failure.localizedDescription, waits: true)
      default: return CloudError.route(failure.localizedDescription, waits: false)
      }
    case .timedOut: return CloudError.timedOut
    case .closed: return CloudError.offline
    case .badDestination: return CloudError.hostNotFound(host)
    // Only web downloads and web seeds keep to the internet, so a cloud connection never meets it.
    case .localDestination: return CloudError.route(failure.localizedDescription, waits: false)
    case .failed(let why):
      // The system's reasons, which come in English.
      let text = why.lowercased()
      if text.contains("refused") { return CloudError.refused(host) }
      if ["dns", "nosuchrecord", "nodename", "servname", "not known", "resolve"].contains(where: { text.contains($0) }) {
        return CloudError.hostNotFound(host)
      }
      return CloudError.offline
    }
  }
}

extension NetworkRouter {
  /// Why `kind` can't go to `host` right now, when the route is why: it's off, or it waits for something. Nil while it may go,
  /// so that whatever failed failed for another reason.
  func refusal(_ kind: TrafficKind, to host: String) -> CloudError? {
    switch decide(for: kind, host: RouteHost(host)) {
    case .off(let why): CloudError.route(why.description, waits: false)
    case .waiting(let why): CloudError.route(why.description, waits: true)
    default: nil
    }
  }

  /// The way for `kind` to `host` once it's there, waiting at most `limit`, and in the cloud's words when it isn't.
  func cloudRoute(_ kind: TrafficKind, to host: String, waitingAtMost limit: Duration) async throws -> Route {
    do {
      return try await route(for: kind, host: RouteHost(host), transport: .tcp, waitingAtMost: limit)
    } catch {
      throw CloudError.from(route: error, host: host)
    }
  }
}

/// How FTP goes out, and on Android the requests that libcurl sends to a server whose certificate the person trusted
/// (`PinnedHTTP`, `.cloud`). Straight there while the route says so; otherwise through the relay as a SOCKS5 proxy that looks
/// names up itself, which binds to the VPN or goes through the person's proxy, and closes what it carries once that's no longer
/// the way. curl takes it as it is. It holds the relay's password, so it's never logged.
struct FTPWay: Sendable, Hashable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
  /// What it was decided with. A connection that was made with it is closed once that's no longer the way.
  let route: Route
  /// `socks5h://ftp:password@127.0.0.1:port`, or nil for straight there.
  let proxy: String?

  var description: String { proxy == nil ? "direct" : "relay" }
  var debugDescription: String { description }
  var customMirror: Mirror { Mirror(self, children: ["route": route], displayStyle: .struct) }

  /// The way to `host` now. It waits while the route isn't ready, at most `limit`.
  static func current(
    _ kind: TrafficKind = .ftp, to host: String, router: NetworkRouter, relay: LocalRelay, waitingAtMost limit: Duration = .seconds(30)
  ) async throws -> FTPWay {
    let route = try await router.cloudRoute(kind, to: host, waitingAtMost: limit)
    if case .direct = route.decision { return FTPWay(route: route, proxy: nil) }
    do {
      return FTPWay(route: route, proxy: try await relay.access(for: kind).socksURL.absoluteString)
    } catch {
      throw CloudError.from(route: error, host: host)
    }
  }
}
