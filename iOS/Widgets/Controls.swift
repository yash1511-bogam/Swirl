import AppIntents
import SwiftUI
import WidgetKit

// Controls for Control Center, the Lock Screen and the Action button.

struct AlternativeSpeedsControl: ControlWidget {
  static let kind = "app.bitrig.swirl.control.alternative-speeds"

  var body: some ControlWidgetConfiguration {
    StaticControlConfiguration(kind: Self.kind, provider: Provider()) { isOn in
      ControlWidgetToggle("Alternative Speeds", isOn: isOn, action: SetAlternativeSpeedsIntent()) { isOn in
        Label(isOn ? "Limited" : "Full Speed", systemImage: isOn ? "tortoise.fill" : "tortoise")
      }
      .tint(.orange)
    }
    .displayName("Alternative Speeds")
    .description("Switch Swirl to its alternative speed limits.")
  }

  struct Provider: ControlValueProvider {
    var previewValue: Bool { false }
    func currentValue() async throws -> Bool { SharedTransferState.read()?.alternativeSpeeds ?? false }
  }
}

struct PauseAllControl: ControlWidget {
  static let kind = "app.bitrig.swirl.control.pause-all"

  var body: some ControlWidgetConfiguration {
    StaticControlConfiguration(kind: Self.kind) {
      ControlWidgetButton(action: PauseAllTransfersIntent()) { Label("Pause All Transfers", systemImage: "pause.fill") }
    }
    .displayName("Pause All Transfers")
    .description("Pause everything Swirl is transferring.")
  }
}

struct ResumeAllControl: ControlWidget {
  static let kind = "app.bitrig.swirl.control.resume-all"

  var body: some ControlWidgetConfiguration {
    StaticControlConfiguration(kind: Self.kind) {
      ControlWidgetButton(action: ResumeAllTransfersIntent()) { Label("Resume All Transfers", systemImage: "play.fill") }
    }
    .displayName("Resume All Transfers")
    .description("Carry on with everything that’s paused.")
  }
}

struct AddFromClipboardControl: ControlWidget {
  static let kind = "app.bitrig.swirl.control.add-from-clipboard"

  var body: some ControlWidgetConfiguration {
    StaticControlConfiguration(kind: Self.kind) {
      ControlWidgetButton(action: AddFromClipboardIntent()) { Label("Add Copied Link", systemImage: "link.badge.plus") }
    }
    .displayName("Add Copied Link")
    .description("Open Swirl and add the link you copied.")
  }
}
