import AppIntents
import SwiftUI
import WidgetKit

// Controls for Control Center and the menu bar (macOS 26+). Each acts on what Swirl shows, or on the place chosen for it: this Mac
// or a paired server (ServerIntents.swift). macOS runs their intents here, in the extension, which can't reach a server: what's
// meant for one goes to the app, and says so when it isn't open.

/// A Control Center and menu bar control for alternative speed limits.
struct AlternativeSpeedsControl: ControlWidget {
  static let kind = "app.bitrig.new.4a9493cd-a8ca-4a1b-bc9c-1b0f0facd177.control.alternative-speeds"

  var body: some ControlWidgetConfiguration {
    AppIntentControlConfiguration(kind: Self.kind, provider: Provider()) { value in
      ControlWidgetToggle("Alternative Speeds", isOn: value.isOn, action: SetAlternativeSpeedsIntent(source: value.source)) { isOn in
        // A server's speed limits are its settings, which only a device that manages it may change.
        Label(value.mayChange ? (isOn ? "Limited" : "Full Speed") : "Not Allowed", systemImage: "tortoise")
      }
      .tint(.accentColor)
      .disabled(!value.mayChange)
    }
    .displayName("Alternative Speeds")
    .description("Switch Swirl to its alternative speed limits.")
  }

  struct Value: Sendable {
    var isOn: Bool
    var source: TransferSourceEntity?
    var mayChange = true
  }

  struct Provider: AppIntentControlValueProvider {
    func previewValue(configuration: ControlSourceIntent) -> Value { Value(isOn: false, source: configuration.source) }

    func currentValue(configuration: ControlSourceIntent) async throws -> Value {
      let place = ServerRoute.place(of: configuration.source)
      let mayChange = if case .server(let server) = place { server.mayManage } else { true }
      return Value(isOn: SharedTransferState.read(place)?.alternativeSpeeds ?? false, source: configuration.source, mayChange: mayChange)
    }
  }
}

/// A Control Center button that pauses every transfer.
struct PauseAllControl: ControlWidget {
  static let kind = "app.bitrig.new.4a9493cd-a8ca-4a1b-bc9c-1b0f0facd177.control.pause-all"

  var body: some ControlWidgetConfiguration {
    AppIntentControlConfiguration(kind: Self.kind, provider: ControlRights()) { place in
      ControlWidgetButton(action: PauseAllTransfersIntent(source: place.source)) {
        Label("Pause All Transfers", systemImage: "pause.fill")
      }
      // A server that only lets this Mac look gets nothing that would change it.
      .disabled(!place.mayControl)
    }
    .displayName("Pause All Transfers")
    .description("Pause everything Swirl is transferring.")
  }
}

/// A Control Center button that carries on with everything that's paused.
struct ResumeAllControl: ControlWidget {
  static let kind = "app.bitrig.new.4a9493cd-a8ca-4a1b-bc9c-1b0f0facd177.control.resume-all"

  var body: some ControlWidgetConfiguration {
    AppIntentControlConfiguration(kind: Self.kind, provider: ControlRights()) { place in
      ControlWidgetButton(action: ResumeAllTransfersIntent(source: place.source)) {
        Label("Resume All Transfers", systemImage: "play.fill")
      }
      .disabled(!place.mayControl)
    }
    .displayName("Resume All Transfers")
    .description("Carry on with everything that’s paused.")
  }
}

/// A Control Center button that opens Swirl and adds the link that was copied, wherever Swirl shows.
struct AddFromClipboardControl: ControlWidget {
  static let kind = "app.bitrig.new.4a9493cd-a8ca-4a1b-bc9c-1b0f0facd177.control.add-from-clipboard"

  var body: some ControlWidgetConfiguration {
    StaticControlConfiguration(kind: Self.kind) {
      ControlWidgetButton(action: AddFromClipboardIntent()) { Label("Add Copied Link", systemImage: "link.badge.plus") }
    }
    .displayName("Add Copied Link")
    .description("Open Swirl and add the link you copied.")
  }
}
