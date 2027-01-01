import Foundation
import NetworkRoute

/// The way yt-dlp and FFmpeg go out. They can't be bound to the VPN or be told the route, so they always go through
/// Swirl's relay on this device, also while the route is straight there: it applies the route of `.mediaTools` to every
/// connection, looks names up that way, waits while it isn't ready, and closes what it carries when the way changes. yt-dlp
/// then tries again by itself, the new way, so a download goes on.
///
/// The app makes it, because only the app has the router: the Mac's media service is handed it with every job. It holds the
/// relay's password of this start, so it's never saved, and its descriptions leave that out.
public struct MediaWay: Codable, Sendable, Hashable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
  /// The relay's proxy variables, for the tools that are programs of their own: yt-dlp, and FFmpeg, which gets them from yt-dlp.
  /// Others on a Mac could read an argument, but not these.
  let environment: [String: String]
  /// For yt-dlp inside the app on iOS, where the environment is the whole app's.
  let arguments: [String]
  /// The only place FFmpeg's sandbox on a Mac lets it connect to.
  let sandboxAddress: String
  /// The relay for newer versions of yt-dlp (`.mediaUpdates`). The Mac's media service has no router of its own, so it goes
  /// through the app's.
  let updates: Relay

  struct Relay: Codable, Sendable, Hashable {
    let port: UInt16
    let username: String
    let password: String
  }

  public init(tools: RelayAccess, updates: RelayAccess) {
    environment = tools.environment
    arguments = tools.ytdlpArguments
    sandboxAddress = tools.sandboxAddress
    self.updates = Relay(port: updates.port, username: updates.username, password: updates.password)
  }

  /// The way for now, once the route of `.mediaTools` is ready. It waits while what the person chose isn't there, at most
  /// `limit`, and then says why, or at once when it's off.
  /// - Parameter keepingToTheInternet: For what a paired device that doesn't manage this one asked for from afar: every
  ///   connection of the tools has to reach the internet, which the relay checks after every lookup and redirect.
  public static func current(
    router: NetworkRouter = .shared, relay: LocalRelay = .shared, waitingAtMost limit: Duration = .seconds(30), keepingToTheInternet: Bool = false
  ) async throws -> MediaWay {
    do {
      _ = try await router.route(for: .mediaTools, transport: .tcp, waitingAtMost: limit)
      return MediaWay(
        tools: try await relay.access(for: .mediaTools, keepingToTheInternet: keepingToTheInternet), updates: try await relay.access(for: .mediaUpdates))
    } catch let error as RouteError {
      switch error {
      case .off(let why): throw MediaError.route(why.description, waits: false)
      case .notReady(let why): throw MediaError.route(why.description, waits: true)
      default: throw MediaError.route(error.localizedDescription, waits: true)
      }
    }
  }

  public var description: String { "relay \(sandboxAddress)" }
  public var debugDescription: String { description }
  public var customMirror: Mirror { Mirror(self, children: ["sandboxAddress": sandboxAddress], displayStyle: .struct) }
}
