import AppIntents
import Foundation

// On a phone the app is usually asleep when a widget's button is pressed. A `LiveActivityIntent` wakes it, so
// that pausing and resuming really happen instead of waiting for the app to be opened. For a paired server it's what makes
// them possible at all: only the app holds this device's key (ServerIntents.swift).
extension PauseAllTransfersIntent: LiveActivityIntent {}
extension ResumeAllTransfersIntent: LiveActivityIntent {}
extension PauseTransferIntent: LiveActivityIntent {}
extension ResumeTransferIntent: LiveActivityIntent {}
extension SetAlternativeSpeedsIntent: LiveActivityIntent {}

/// Opens Swirl with whatever link is on the clipboard, for Control Center and the Action button.
struct AddFromClipboardIntent: AppIntent {
  static let title: LocalizedStringResource = "Add Link from Clipboard"
  static let description = IntentDescription("Opens Swirl and adds the magnet link or web address you copied.")
  static let supportedModes: IntentModes = .foreground

  func perform() async throws -> some IntentResult {
    // Only the app that's in front may read the clipboard.
    UserDefaults(suiteName: SharedFolder.group)?.set(true, forKey: Self.key)
    SharedCommands.send(.open(nil))
    return .result()
  }

  private static let key = "addsFromClipboard"

  /// Whether this was asked for since the last time the app looked.
  static func take() -> Bool {
    let defaults = UserDefaults(suiteName: SharedFolder.group)
    defer { defaults?.removeObject(forKey: key) }
    return defaults?.bool(forKey: key) == true
  }
}
