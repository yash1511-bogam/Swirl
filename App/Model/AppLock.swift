#if canImport(LocalAuthentication) && canImport(SwiftUI)
import LocalAuthentication
import SwiftUI
#if os(macOS)
import AppKit
#endif

/// Covers Swirl's screens until the person shows it's them, with Face ID, Touch ID or what unlocks the device, when they turned
/// the lock on. It keeps others from looking into Swirl on a device that's unlocked. It doesn't encrypt anything more:
/// the files are protected by the device's own lock and encryption (Docs/SECURITY-MODEL.md). Android has its own in
/// `system/AppLock.kt`.
@MainActor @Observable
final class AppLock {
  /// Whether the screens are covered.
  private(set) var isLocked: Bool
  private(set) var isAsking = false
  /// Why it can't be turned on, for the Privacy page.
  private(set) var problem: String?
  @ObservationIgnored private let settings: AppSettings
  @ObservationIgnored private var leftAt: Date?
  @ObservationIgnored private var observers: [any NSObjectProtocol] = []
  /// A short trip away, such as to pick a file in another app, doesn't lock it.
  static let grace: TimeInterval = 30

  var isOn: Bool { settings.locksApp }

  init(settings: AppSettings) {
    self.settings = settings
    isLocked = settings.locksApp
    #if os(macOS)
    // A Mac stays with Swirl open for days, so it locks with the Mac: when the screen locks, or the Mac sleeps. It asks once
    // Swirl is in front again.
    let workspace = NSWorkspace.shared.notificationCenter
    for name in [NSWorkspace.screensDidSleepNotification, NSWorkspace.willSleepNotification, NSWorkspace.sessionDidResignActiveNotification] {
      observers.append(workspace.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in MainActor.assumeIsolated { self?.lockNow() } })
    }
    observers.append(
      DistributedNotificationCenter.default().addObserver(forName: .init("com.apple.screenIsLocked"), object: nil, queue: .main) { [weak self] _ in
        MainActor.assumeIsolated { self?.lockNow() }
      })
    observers.append(
      NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
        MainActor.assumeIsolated { self?.unlock() }
      })
    #endif
  }

  /// When the app goes to the background.
  func wentAway() {
    if settings.locksApp, leftAt == nil { leftAt = .now }
  }

  /// When the app is in front again. It asks at once if it's locked.
  func cameBack() {
    if let leftAt, settings.locksApp, Date.now.timeIntervalSince(leftAt) >= Self.grace { isLocked = true }
    leftAt = nil
    if !settings.locksApp { isLocked = false }
    if isLocked { unlock() }
  }

  func lockNow() {
    if settings.locksApp { isLocked = true }
  }

  /// Asks the system. The screens stay covered until it says yes.
  func unlock() {
    guard isLocked, !isAsking else { return }
    // Without a code there's nothing to ask for, and a lock that can't open would only lock the person out.
    guard settings.locksApp, Self.canAsk else {
      isLocked = false
      return
    }
    isAsking = true
    Task {
      let isYes = await Self.ask()
      isAsking = false
      if isYes { isLocked = false }
    }
  }

  /// Asks first, so that the lock is known to open before it's needed.
  func turnOn() {
    guard Self.canAsk else {
      problem = String(localized: "Set a code for this device first. Without one, Swirl has nothing to ask for.")
      return
    }
    problem = nil
    Task {
      if await Self.ask() { settings.locksApp = true }
    }
  }

  func turnOff() {
    settings.locksApp = false
    isLocked = false
    problem = nil
  }

  private static var canAsk: Bool { LAContext().canEvaluatePolicy(.deviceOwnerAuthentication, error: nil) }

  private static func ask() async -> Bool {
    let context = LAContext()
    return (try? await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: String(localized: "Unlock Swirl"))) ?? false
  }
}

/// What shows instead of Swirl's screens while it's locked.
struct LockCover: View {
  let lock: AppLock

  var body: some View {
    VStack(spacing: 20) {
      Image(systemName: "lock.fill").font(.system(size: 44)).foregroundStyle(.secondary).accessibilityHidden(true)
      Text(String(localized: "Swirl Is Locked")).font(.title2.bold()).multilineTextAlignment(.center).accessibilityAddTraits(.isHeader)
      Button(String(localized: "Unlock")) { lock.unlock() }
        .buttonStyle(.borderedProminent)
        .controlSize(.large)
        .keyboardShortcut(.defaultAction)
        .disabled(lock.isAsking)
    }
    .padding(40)
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .background(.background)
  }
}

extension View {
  /// Covers the view while Swirl is locked, and also while it isn't in front if the lock is on, so that the app switcher shows
  /// nothing of it either. What's behind can't be reached with VoiceOver or the keyboard meanwhile.
  func lockable(_ lock: AppLock, isInFront: Bool = true) -> some View {
    let isCovered = lock.isLocked || (lock.isOn && !isInFront)
    return accessibilityHidden(isCovered)
      .disabled(isCovered)
      .overlay {
        if isCovered { LockCover(lock: lock).transition(.opacity) }
      }
  }
}
#endif
