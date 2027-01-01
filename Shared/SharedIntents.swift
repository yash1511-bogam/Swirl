import AppIntents
import Foundation
import WidgetKit

/// Intents that widgets, the Control Center control and Shortcuts all use.
///
/// They run in whichever process the system chooses (often the widget extension), so they
/// never touch the engine directly: they queue a command for the running app, update the
/// shared snapshot optimistically, and ask WidgetKit to refresh. What's meant for a paired
/// server goes to the app as well, which holds the connection (ServerIntents.swift).

struct PauseAllTransfersIntent: AppIntent {
  static let title: LocalizedStringResource = "Pause All Transfers"
  static let description = IntentDescription("Pauses every transfer in Swirl.")

  /// This device, a paired server, or nothing for what Swirl shows (ServerIntents.swift).
  @Parameter(title: "Swirl")
  var source: TransferSourceEntity?

  init() {}
  init(source: TransferSourceEntity?) { self.source = source }

  func perform() async throws -> some IntentResult {
    if let server = try await ServerRoute.send(.pauseAll, for: source, needs: .control) {
      SharedTransferState.modify(server: server.id) { $0.pauseEverything() }
    } else {
      SharedCommands.send(.pauseAll)
      SharedTransferState.modify { $0.pauseEverything() }
    }
    WidgetCenter.shared.reloadAllTimelines()
    return .result()
  }
}

struct ResumeAllTransfersIntent: AppIntent {
  static let title: LocalizedStringResource = "Resume All Transfers"
  static let description = IntentDescription("Resumes every paused transfer in Swirl.")

  @Parameter(title: "Swirl")
  var source: TransferSourceEntity?

  init() {}
  init(source: TransferSourceEntity?) { self.source = source }

  func perform() async throws -> some IntentResult {
    if let server = try await ServerRoute.send(.resumeAll, for: source, needs: .control) {
      SharedTransferState.modify(server: server.id) { $0.resumeEverything() }
    } else {
      SharedCommands.send(.resumeAll)
      SharedTransferState.modify { $0.resumeEverything() }
    }
    WidgetCenter.shared.reloadAllTimelines()
    return .result()
  }
}

struct SetAlternativeSpeedsIntent: SetValueIntent {
  static let title: LocalizedStringResource = "Set Alternative Speed Limits"
  static let description = IntentDescription("Turns Swirl’s alternative speed limits on or off.")

  @Parameter(title: "Alternative Speed Limits")
  var value: Bool

  @Parameter(title: "Swirl")
  var source: TransferSourceEntity?

  init() {}
  init(source: TransferSourceEntity?) { self.source = source }
  init(value: Bool, source: TransferSourceEntity? = nil) {
    self.value = value
    self.source = source
  }

  func perform() async throws -> some IntentResult {
    // A server's speed limits are its settings, which only a device that manages it may change.
    if let server = try await ServerRoute.send(.setAlternativeSpeeds(value), for: source, needs: .manage) {
      SharedTransferState.modify(server: server.id) { $0.alternativeSpeeds = value }
    } else {
      SharedCommands.send(.setAlternativeSpeeds(value))
      SharedTransferState.modify { $0.alternativeSpeeds = value }
    }
    WidgetCenter.shared.reloadAllTimelines()
    ControlCenter.shared.reloadAllControls()
    return .result()
  }
}

struct PauseTransferIntent: AppIntent {
  static let title: LocalizedStringResource = "Pause Transfer"
  static let isDiscoverable = false

  @Parameter(title: "Transfer Identifier")
  var transferID: String

  @Parameter(title: "Swirl")
  var source: TransferSourceEntity?

  init() {}
  init(transferID: String, source: TransferSourceEntity? = nil) {
    self.transferID = transferID
    self.source = source
  }

  func perform() async throws -> some IntentResult {
    if let server = try await ServerRoute.send(.pause(transferID), for: source, needs: .control) {
      SharedTransferState.modify(server: server.id) { $0.pause(transferID) }
    } else {
      SharedCommands.send(.pause(transferID))
      SharedTransferState.modify { $0.pause(transferID) }
    }
    WidgetCenter.shared.reloadAllTimelines()
    return .result()
  }
}

struct ResumeTransferIntent: AppIntent {
  static let title: LocalizedStringResource = "Resume Transfer"
  static let isDiscoverable = false

  @Parameter(title: "Transfer Identifier")
  var transferID: String

  @Parameter(title: "Swirl")
  var source: TransferSourceEntity?

  init() {}
  init(transferID: String, source: TransferSourceEntity? = nil) {
    self.transferID = transferID
    self.source = source
  }

  func perform() async throws -> some IntentResult {
    if let server = try await ServerRoute.send(.resume(transferID), for: source, needs: .control) {
      SharedTransferState.modify(server: server.id) { $0.resume(transferID) }
    } else {
      SharedCommands.send(.resume(transferID))
      SharedTransferState.modify { $0.resume(transferID) }
    }
    WidgetCenter.shared.reloadAllTimelines()
    return .result()
  }
}

struct OpenSwirlIntent: AppIntent {
  /// Shortcuts and controls people already set up know it by this name.
  static let persistentIdentifier = "OpenSwiftTorrentIntent"
  static let title: LocalizedStringResource = "Open Swirl"
  static let description = IntentDescription("Opens the Swirl window.")
  static let supportedModes: IntentModes = .foreground

  func perform() async throws -> some IntentResult {
    SharedCommands.send(.open(nil))
    return .result()
  }
}

struct OpenTransferIntent: AppIntent {
  static let title: LocalizedStringResource = "Open Transfer"
  static let isDiscoverable = false
  static let supportedModes: IntentModes = .foreground

  @Parameter(title: "Transfer Identifier")
  var transferID: String

  init() {}
  init(transferID: String) { self.transferID = transferID }

  func perform() async throws -> some IntentResult {
    SharedCommands.send(.open(transferID))
    return .result()
  }
}

#if os(macOS)
/// Opens Swirl with whatever link is on the clipboard, for Control Center and Shortcuts. The app reads the clipboard once it's
/// open. The iPhone's is in iOS/Shared/PhoneIntents.swift.
struct AddFromClipboardIntent: AppIntent {
  static let title: LocalizedStringResource = "Add Link from Clipboard"
  static let description = IntentDescription("Opens Swirl and adds the magnet link or web address you copied.")
  static let supportedModes: IntentModes = .foreground

  func perform() async throws -> some IntentResult {
    SharedCommands.send(.addFromClipboard)
    return .result()
  }
}
#endif
