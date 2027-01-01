#if os(Android)
import Android
#elseif os(Linux)
import Glibc
#endif
import Foundation

extension RoutedURLSession {
  /// For loads that someone watches as they come, with `delegate`, such as the engine's, which keep within a limit what
  /// servers send. The sessions are made here, so that every one of them follows the route.
  public convenience init(
    _ kind: TrafficKind, router: NetworkRouter = .shared, relay: LocalRelay = .shared,
    configuration: @escaping @Sendable () -> URLSessionConfiguration = { .ephemeral }, delegate: any URLSessionDelegate & Sendable
  ) {
    self.init(kind, router: router, relay: relay, configuration: configuration) { settings in
      URLSession(configuration: settings, delegate: delegate, delegateQueue: HoldingQueue.forSession(of: delegate))
    }
  }
}
