import SwiftUI

/// "Keep working in the background" on the General page (BackgroundWork.swift). What macOS says about it is read again whenever
/// Swirl comes forward, because the person can change it in System Settings.
struct BackgroundWorkSection: View {
  @Environment(AppSettings.self) private var settings
  @State private var status = BackgroundWork.Status.off
  /// What went wrong the last time the switch was used.
  @State private var failure: String?

  var body: some View {
    CardSection {
      Toggle("Keep working in the background", isOn: Binding { settings.keepsWorkingInBackground } set: { turn($0) })
      if settings.keepsWorkingInBackground, status == .needsApproval {
        LabeledContent("Switched off in System Settings") {
          Button("Open System Settings", action: BackgroundWork.openLoginItems)
        }
      }
    } header: {
      Text("Background")
    } footer: {
      VStack(alignment: .leading, spacing: 4) {
        if let problem { Text(problem) }
        Text(
          "When you quit Swirl, its transfers, feeds, watched folders and uploads go on without a window, and they start again when you log in. Nothing shows in the Dock or the menu bar until you open Swirl again."
        )
        Text("The Mac has to be on and awake: while files move, Swirl keeps it awake as chosen under Sleep.")
        Text("To see it or switch it off, go to System Settings › General › Login Items & Extensions. macOS may ask you there to allow it.")
      }
      .foregroundStyle(.secondary)
    }
    .onAppear(perform: refresh)
    .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in refresh() }
  }

  /// What's wrong now: the last failure, or macOS and the person's choice disagreeing.
  private var problem: String? {
    if let failure { return failure }
    switch (settings.keepsWorkingInBackground, status) {
    case (true, .off), (true, .unavailable): return BackgroundWork.misplacedWords
    case (false, .on), (false, .needsApproval): return BackgroundWork.stillOnWords
    default: return nil
    }
  }

  private func turn(_ on: Bool) {
    // Saved first, so that the background part finds the choice when macOS starts it.
    settings.keepsWorkingInBackground = on
    failure = BackgroundWork.turn(on)
    if on, failure != nil { settings.keepsWorkingInBackground = false }
    refresh()
  }

  private func refresh() { status = BackgroundWork.status }
}
