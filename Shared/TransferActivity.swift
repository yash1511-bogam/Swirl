import ActivityKit
import AppIntents
import Foundation

/// The Live Activity shown while transfers download or upload. Native Live Activities need macOS 27.3;
/// macOS 26 only mirrors the ones from an iPhone.
@available(macOS 27.3, *)
struct TransferActivityAttributes: ActivityAttributes {
  struct ContentState: Codable, Hashable, Sendable {
    struct Item: Codable, Hashable, Sendable {
      var name: String
      var isUpload: Bool
      /// Nil while the size is still unknown (magnet links fetching metadata).
      var progress: Double?
      var rate: Double
    }

    /// The paired server whose transfers it shows, while the app follows it with its connection.
    struct Server: Codable, Hashable, Sendable {
      var id: String
      var name: String
      /// Whether this device may pause and resume there.
      var mayControl: Bool
      /// The app can't follow it any more, so nothing it shows moves.
      var isLost = false
    }

    /// The transfer's name, or a summary such as "3 downloads".
    var title: String
    var isUploading: Bool
    /// Combined progress, or nil while no size is known.
    var progress: Double?
    /// The first few transfers, and how many there are in all.
    var items: [Item]
    var count: Int
    var downloadRate: Double
    var uploadRate: Double
    var eta: Double?
    /// Nil for this device's own transfers. An activity from an earlier version has none.
    var server: Server?
    #if os(iOS)
    /// Paused from the activity, which then offers to carry on instead of disappearing.
    var isPaused = false
    #endif
  }
}

/// Pauses everything from the Live Activity. Unlike widget intents, this runs in the app's own
/// process, so it works even when the build has no App Group.
@available(macOS 27.3, *)
struct PauseAllFromActivityIntent: LiveActivityIntent {
  static let title: LocalizedStringResource = "Pause All Transfers"
  static let isDiscoverable = false

  /// The paired server it follows, by its ID, or nil for this device.
  @Parameter(title: "Server")
  var server: String?

  init() {}
  init(server: String?) { self.server = server }

  func perform() async throws -> some IntentResult {
    if let server { try await ActivityOrders.send(.pauseAll, to: server) } else { SharedCommands.send(.pauseAll) }
    return .result()
  }
}

#if os(iOS)
/// Carries on with everything that was paused.
struct ResumeAllFromActivityIntent: LiveActivityIntent {
  static let title: LocalizedStringResource = "Resume All Transfers"
  static let isDiscoverable = false

  @Parameter(title: "Server")
  var server: String?

  init() {}
  init(server: String?) { self.server = server }

  func perform() async throws -> some IntentResult {
    if let server { try await ActivityOrders.send(.resumeAll, to: server) } else { SharedCommands.send(.resumeAll) }
    return .result()
  }
}
#endif

/// What the activity's buttons ask of the server it follows, which the app does with its connection (ServerWidgets.swift).
enum ActivityOrders {
  static func send(_ command: SharedCommand, to server: String) async throws {
    guard SharedServers.isServerID(server) else { return }
    let order = ServerOrder(server: server, command: command)
    if try await ServerOrderDesk.perform(order) { return }
    ServerOrders.send(order)
  }
}
