import MediaKit
import TorrentEngine
import UIKit
import WidgetKit

/// Publishes the shared transfer summary for widgets, controls and Shortcuts. See `WidgetPace` for when.
@MainActor
final class WidgetBridge {
  private let pace = WidgetPace()

  func publish(_ update: SessionUpdate, media: [MediaItem], active: ActiveTransfers, alternativeSpeeds: Bool, includeCompleted: Bool) {
    let state = SharedTransferState(update, media: media, active: active, alternativeSpeeds: alternativeSpeeds, includeCompleted: includeCompleted)
    // The app covers the widgets while it's in front. In the background, every time counts.
    if pace.publish(state, pause: UIApplication.shared.applicationState == .active ? 60 : 120) { reload() }
  }

  func reload() {
    WidgetCenter.shared.reloadAllTimelines()
    ControlCenter.shared.reloadAllControls()
  }

  /// iOS is about to stop the app. The widgets keep the progress, but not speeds that are no longer true.
  func appWillPause() {
    SharedTransferState.modify { $0.stop() }
    pace.forget()
    reload()
  }
}

/// Receives commands from widgets, controls, Live Activities and Shortcuts through a Darwin notification.
@MainActor
final class CommandObserver {
  private let handler: ([SharedCommand]) -> Void

  init(handler: @escaping ([SharedCommand]) -> Void) {
    self.handler = handler
    CFNotificationCenterAddObserver(
      CFNotificationCenterGetDarwinNotifyCenter(), Unmanaged.passUnretained(self).toOpaque(),
      { _, observer, _, _, _ in
        guard let observer else { return }
        let instance = Unmanaged<CommandObserver>.fromOpaque(observer).takeUnretainedValue()
        Task { @MainActor in instance.drain() }
      },
      SharedCommands.notificationName as CFString, nil, .deliverImmediately)
  }

  func drain() {
    let commands = SharedCommands.drain()
    if !commands.isEmpty { handler(commands) }
  }
}
