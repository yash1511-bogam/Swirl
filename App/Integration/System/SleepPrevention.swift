import AppKit
import IOKit.pwr_mgt
import Observation
import OSLog
import TorrentEngine

/// Keeps the Mac from going to sleep by itself while something really moves, as the person chose, and on battery only down
/// to the level they chose. The display can still turn off. Closing the lid or choosing Sleep always puts the Mac to
/// sleep: no app can prevent that.
///
/// It holds one IOKit assertion against idle sleep, named so that `pmset -g assertions` shows Swirl and why. The assertion
/// runs out by itself unless it's renewed now and then, so even a Swirl that hangs can't keep the Mac awake for long, and
/// macOS ends it with the app. After waking up, the engine is told, so that it reconnects at once.
@MainActor
@Observable
final class SleepPrevention {
  /// Swirl keeps the Mac awake now.
  private(set) var isKeepingAwake = false
  /// Something moves, but the battery is down to the chosen level, so the Mac may sleep.
  private(set) var isHeldBackByBattery = false

  /// All the work there is. "When everything is done" goes by the same list (WhenDone.swift).
  @ObservationIgnored let work: WorkMonitor
  @ObservationIgnored private let settings: AppSettings
  @ObservationIgnored private let session: TorrentSession
  @ObservationIgnored private let power = PowerSupply.shared
  @ObservationIgnored private var assertion: (id: IOPMAssertionID, name: String, details: String)?
  @ObservationIgnored private var renewal: Task<Void, Never>?
  @ObservationIgnored private var observers: [any NSObjectProtocol] = []
  @ObservationIgnored private var isRunning = false
  /// Goes up whenever watching starts again, so that only the newest watch carries on.
  @ObservationIgnored private var generation = 0
  @ObservationIgnored private let logger = Logger(subsystem: "Swirl", category: "Sleep")

  /// How long the assertion lasts unless it's renewed, and how often it is.
  private static let timeout: TimeInterval = 10 * 60
  private static let renewalInterval: Duration = .seconds(3 * 60)

  init(store: TorrentStore, settings: AppSettings) {
    work = WorkMonitor(store: store)
    self.settings = settings
    session = store.session
  }

  func start() {
    guard !isRunning else { return }
    isRunning = true
    work.start()
    observers.append(
      NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
        MainActor.assumeIsolated { self?.woke() }
      })
    observe()
  }

  /// Lets go of the assertion at once and stops watching, when the app quits.
  func stop() {
    guard isRunning else { return }
    isRunning = false
    generation += 1
    for observer in observers { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
    observers = []
    work.stop()
    release()
    if isHeldBackByBattery { isHeldBackByBattery = false }
  }

  // MARK: Deciding

  private func observe() {
    generation += 1
    let current = generation
    withObservationTracking {
      _ = work.state
      _ = settings.keepAwake
      _ = settings.keepAwakeBatteryLevel
      _ = power.state
    } onChange: { [weak self] in
      Task { @MainActor [weak self] in
        guard let self, self.isRunning, self.generation == current else { return }
        self.observe()
      }
    }
    apply()
  }

  /// Holds the assertion or lets it go, as things are now. Pausing, an error or the end of a transfer reach this through
  /// `work`, a setting or the battery through the others.
  private func apply() {
    guard isRunning else { return release() }
    let state = work.state, choice = settings.keepAwake, level = settings.keepAwakeBatteryLevel
    let holds = choice.holds(state, power: power.state, batteryLevel: level)
    let isHeldBack = !holds && choice.holds(state, power: .mains, batteryLevel: level)
    if isHeldBack != isHeldBackByBattery { isHeldBackByBattery = isHeldBack }
    if holds { hold(state) } else { release() }
  }

  // MARK: The assertion

  private func hold(_ state: WorkState) {
    let name = Self.name(for: state), details = Self.details(for: state)
    if let assertion {
      // Only what it says changes.
      if assertion.name != name {
        _ = IOPMAssertionSetProperty(assertion.id, kIOPMAssertionNameKey as CFString, name as CFString)
        _ = IOPMAssertionSetProperty(assertion.id, kIOPMAssertionHumanReadableReasonKey as CFString, Self.reason(for: state) as CFString)
      }
      if assertion.details != details { _ = IOPMAssertionSetProperty(assertion.id, kIOPMAssertionDetailsKey as CFString, details as CFString) }
      self.assertion = (assertion.id, name, details)
      return
    }
    guard let id = create(state, name: name, details: details) else { return }
    assertion = (id, name, details)
    if !isKeepingAwake { isKeepingAwake = true }
    logger.info("Keeping the Mac awake: \(details, privacy: .public)")
    renewal?.cancel()
    renewal = Task { [weak self] in
      while !Task.isCancelled {
        try? await Task.sleep(for: Self.renewalInterval)
        guard !Task.isCancelled, let self else { return }
        self.renew()
      }
    }
  }

  /// An assertion against idle sleep that runs out by itself after `timeout`. The display may still turn off: only the Mac
  /// itself stays awake.
  private func create(_ state: WorkState, name: String, details: String) -> IOPMAssertionID? {
    var id = IOPMAssertionID(0)
    let result = IOPMAssertionCreateWithDescription(
      kIOPMAssertPreventUserIdleSystemSleep as CFString, name as CFString, details as CFString, Self.reason(for: state) as CFString,
      Bundle.main.bundlePath as CFString, Self.timeout, kIOPMAssertionTimeoutActionRelease as CFString, &id)
    guard result == kIOReturnSuccess else {
      logger.error("Couldn't keep the Mac awake: \(result, privacy: .public)")
      return nil
    }
    return id
  }

  /// Puts a new assertion in place of the old one before that runs out, so that there's never a moment without one. A new
  /// time for the old one isn't promised to count from now, and a new one always does. One that ran out meanwhile, such as
  /// during a long sleep, is replaced the same way.
  private func renew() {
    guard let old = assertion else { return }
    let state = work.state
    // If none can be made, the old one stays until it runs out, and the next round tries again.
    guard let id = create(state, name: old.name, details: old.details) else { return }
    assertion = (id, old.name, old.details)
    _ = IOPMAssertionRelease(old.id)
  }

  private func release() {
    renewal?.cancel()
    renewal = nil
    if let assertion {
      _ = IOPMAssertionRelease(assertion.id)
      self.assertion = nil
      logger.info("The Mac may sleep again")
    }
    if isKeepingAwake { isKeepingAwake = false }
  }

  /// The Mac woke up. The engine reconnects at once, and what changed during sleep counts from now.
  private func woke() {
    guard isRunning else { return }
    logger.info("The Mac woke up")
    let session = self.session
    Task { await session.deviceWoke() }
    power.refresh()
    renew()
    apply()
  }

  // MARK: Words

  /// What `pmset -g assertions` shows, for whoever looks into what keeps the Mac awake. macOS doesn't translate it.
  private static func name(for state: WorkState) -> String {
    if !state.moving.isDisjoint(with: transfers) { return "Swirl is transferring files" }
    return state.isMoving ? "Swirl is working on files" : "Swirl is seeding"
  }

  /// The kinds of work that send or receive data. The others only read and write files on this Mac.
  private static let transfers: Set<WorkState.Kind> = [.download, .upload, .media, .cloud, .web, .sync]

  private static func details(for state: WorkState) -> String {
    let moving = WorkState.Kind.allCases.filter { state.moving.contains($0) }.map { kind -> String in
      switch kind {
      case .download: "downloading torrents"
      case .upload: "uploading to peers"
      case .check: "checking torrents"
      case .media: "downloading video or audio"
      case .cloud: "uploading to the cloud"
      case .web: "downloading from the web"
      case .sync: "syncing folders with the cloud"
      case .unpack: "unpacking archives"
      case .move: "moving files"
      case .batch: "changing many transfers"
      }
    }
    let all = moving.isEmpty && state.isSeeding ? ["seeding torrents"] : moving
    return "Keeps the Mac awake while " + all.joined(separator: ", ") + ". The display may sleep."
  }

  /// What macOS may show people, in their language.
  private static func reason(for state: WorkState) -> String {
    if !state.moving.isDisjoint(with: transfers) { return String(localized: "Swirl keeps the Mac awake while files download or upload.") }
    return state.isMoving
      ? String(localized: "Swirl keeps the Mac awake while it works on files.")
      : String(localized: "Swirl keeps the Mac awake while it seeds.")
  }
}
