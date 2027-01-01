import AppKit
import CoreServices
import Observation
import OSLog
import SwiftUI
import TorrentEngine

/// What the Mac does once everything is done: quit Swirl, sleep, or shut down, after a countdown that can be cancelled.
///
/// It's chosen for this time only and never saved, so that the Mac doesn't shut down by surprise on another day. Done is
/// what `WorkState.isDone` says of the same list of work that keeps the Mac awake (`WorkMonitor`): nothing downloads or
/// waits to, is checked, moved or unpacked, goes to the cloud or is kept in step with it, and no batch changes transfers
/// anymore. Seeding doesn't count. Once it happened, or was cancelled, the choice is back to doing nothing.
@MainActor
@Observable
final class WhenDone {
  enum Action: String, CaseIterable, Identifiable {
    case nothing, quit, sleep, shutDown

    var id: String { rawValue }

    var title: String {
      switch self {
      case .nothing: String(localized: "Do Nothing")
      case .quit: String(localized: "Quit Swirl")
      case .sleep: String(localized: "Sleep")
      case .shutDown: String(localized: "Shut Down")
      }
    }
  }

  /// What happens once everything is done.
  var action: Action = .nothing {
    didSet {
      guard action != oldValue else { return }
      if action == .nothing { endCountdown() }
      look()
    }
  }

  /// Seconds left before it happens, while the countdown runs.
  private(set) var secondsLeft: Int?

  @ObservationIgnored private let store: TorrentStore
  /// All the work there is: the list that keeps the Mac awake, too.
  @ObservationIgnored private let work: WorkMonitor
  @ObservationIgnored private var countdown: Task<Void, Never>?
  @ObservationIgnored private var panel: NSPanel?
  @ObservationIgnored private var isRunning = false
  @ObservationIgnored private var generation = 0
  @ObservationIgnored private let logger = Logger(subsystem: "Swirl", category: "WhenDone")

  /// How long the countdown is: long enough to notice it from across the room.
  static let countdownSeconds = 60

  init(store: TorrentStore, work: WorkMonitor) {
    self.store = store
    self.work = work
  }

  func start() {
    guard !isRunning else { return }
    isRunning = true
    observe()
  }

  func stop() {
    isRunning = false
    generation += 1
    endCountdown()
  }

  /// Nothing happens after all, and the choice is back to doing nothing.
  func cancel() { action = .nothing }

  /// Does it at once, without waiting for the countdown to end.
  func now() {
    let chosen = action
    endCountdown()
    action = .nothing
    perform(chosen)
  }

  // MARK: Watching

  private func observe() {
    generation += 1
    let current = generation
    withObservationTracking {
      // This Mac's own work, which goes on while a paired server's transfers are shown.
      _ = work.state
      _ = work.isKnown
    } onChange: { [weak self] in
      Task { @MainActor [weak self] in
        guard let self, self.isRunning, self.generation == current else { return }
        self.observe()
      }
    }
    look()
  }

  /// Whether nothing is left to do but seeding, on this Mac, also while a paired server's transfers are shown. Nothing is
  /// done before the work is known, and once it isn't watched anymore.
  var isEverythingDone: Bool { work.isKnown && work.state.isDone }

  /// Starts the countdown once everything is done, and stops it if something starts again meanwhile.
  private func look() {
    guard isRunning, action != .nothing else { return }
    if isEverythingDone {
      if countdown == nil { beginCountdown() }
    } else if countdown != nil {
      endCountdown()
    }
  }

  // MARK: The countdown

  private func beginCountdown() {
    secondsLeft = Self.countdownSeconds
    showPanel()
    logger.info("Everything is done: \(self.action.rawValue, privacy: .public) after a countdown")
    countdown = Task { [weak self] in
      while !Task.isCancelled {
        try? await Task.sleep(for: .seconds(1))
        guard !Task.isCancelled, let self, let left = self.secondsLeft else { return }
        if left > 1 {
          self.secondsLeft = left - 1
        } else {
          self.now()
          return
        }
      }
    }
  }

  private func endCountdown() {
    countdown?.cancel()
    countdown = nil
    if secondsLeft != nil { secondsLeft = nil }
    panel?.close()
    panel = nil
  }

  /// A small window above everything else, so that the countdown is seen and can be cancelled from wherever the person is.
  private func showPanel() {
    let panel = NSPanel(
      contentRect: NSRect(x: 0, y: 0, width: 380, height: 150), styleMask: [.titled, .nonactivatingPanel, .hudWindow, .utilityWindow], backing: .buffered,
      defer: false)
    panel.title = String(localized: "Everything Is Done")
    panel.level = .floating
    panel.isFloatingPanel = true
    panel.hidesOnDeactivate = false
    panel.isReleasedWhenClosed = false
    panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
    panel.contentView = NSHostingView(rootView: WhenDonePanel(whenDone: self).background(GlassWindow(cornerRadius: 0)))
    panel.center()
    panel.orderFrontRegardless()
    self.panel = panel
  }

  // MARK: Doing it

  private func perform(_ action: Action) {
    switch action {
    case .nothing: return
    case .quit: NSApp.terminate(nil)
    case .sleep: tellLoginWindow(Self.sleepEvent, failure: String(localized: "Swirl Couldn’t Put the Mac to Sleep"))
    case .shutDown: tellLoginWindow(Self.shutDownEvent, failure: String(localized: "Swirl Couldn’t Shut Down the Mac"))
    }
  }

  /// The loginwindow does what the Apple menu does. Apps are asked to quit first, Swirl among them, which saves everything.
  private static let coreEvents: AEEventClass = 0x6165_7674  // 'aevt'
  private static let sleepEvent: AEEventID = 0x736C_6570  // 'slep'
  private static let shutDownEvent: AEEventID = 0x7368_7574  // 'shut'

  private func tellLoginWindow(_ event: AEEventID, failure title: String) {
    let target = NSAppleEventDescriptor(bundleIdentifier: "com.apple.loginwindow")
    let message = NSAppleEventDescriptor(
      eventClass: Self.coreEvents, eventID: event, targetDescriptor: target, returnID: AEReturnID(-1), transactionID: AETransactionID(0))
    do {
      _ = try message.sendEvent(options: [.noReply], timeout: 10)
    } catch {
      logger.error("loginwindow didn't take the event: \(error.kindForLog, privacy: .public)")
      store.presentedError = PresentedError(
        title: title, message: String(localized: "Allow Swirl to control the Mac in System Settings › Privacy & Security › Automation, then try again."))
    }
  }
}

/// The countdown, with a way to cancel it and one to do it at once.
private struct WhenDonePanel: View {
  let whenDone: WhenDone
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      HStack(spacing: 14) {
        Text((whenDone.secondsLeft ?? 0).formatted())
          .font(.system(size: 34, weight: .semibold, design: .rounded))
          .monospacedDigit()
          .contentTransition(reduceMotion ? .identity : .numericText(countsDown: true))
          .frame(minWidth: 56)
          .accessibilityLabel(String(localized: "Seconds left: \(whenDone.secondsLeft ?? 0)"))
        Text(Self.message(whenDone.action))
          .font(.callout)
          .fixedSize(horizontal: false, vertical: true)
      }
      HStack {
        Spacer()
        // Doing it at once is never what a stray key press does.
        Button(String(localized: "Cancel"), role: .cancel) { whenDone.cancel() }
          .keyboardShortcut(.cancelAction)
        Button(Self.now(whenDone.action)) { whenDone.now() }
      }
    }
    .padding(20)
    .frame(width: 380)
  }

  static func message(_ action: WhenDone.Action) -> String {
    switch action {
    case .nothing: ""
    case .quit: String(localized: "Swirl quits when the countdown ends.")
    case .sleep: String(localized: "The Mac goes to sleep when the countdown ends.")
    case .shutDown: String(localized: "The Mac shuts down when the countdown ends.")
    }
  }

  static func now(_ action: WhenDone.Action) -> String {
    switch action {
    case .nothing: ""
    case .quit: String(localized: "Quit Now")
    case .sleep: String(localized: "Sleep Now")
    case .shutDown: String(localized: "Shut Down Now")
    }
  }
}

/// The choice in the app menu, next to quitting, for this time only.
struct WhenDoneCommands: Commands {
  let whenDone: WhenDone

  var body: some Commands {
    CommandGroup(before: .appTermination) {
      Picker("When Everything Is Done", selection: Binding(get: { whenDone.action }, set: { whenDone.action = $0 })) {
        ForEach(WhenDone.Action.allCases) { Text($0.title).tag($0) }
      }
      Divider()
    }
  }
}
