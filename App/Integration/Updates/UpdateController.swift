import AppKit
import OSLog
import Observation
import Sparkle
import SwiftUI

/// Keeps Swirl up to date with Sparkle, the updater most apps outside the Mac App Store use.
///
/// Sparkle checks a feed (the appcast) attached to the newest GitHub release, verifies each download
/// against the public key in Info.plist, and installs it. What it shows while it does that is Swirl's own:
/// this class is told of every step and says it where someone clicks, in the sidebar, in Settings and in a
/// small window. Sparkle's own automatic downloads aren't used. They say nothing until they're done, and
/// as long as one is running nobody can ask for the update either.
///
/// Builds without a signing key can't install updates by themselves, so they look at the project's releases on
/// GitHub and offer the download. See Docs/RELEASE.md for publishing an update.
@Observable
@MainActor
final class UpdateController: NSObject {
  /// A newer version, and how far along it is.
  struct AvailableUpdate: Equatable {
    enum Stage: Equatable {
      case found
      /// The total is 0 until it's known.
      case downloading(received: Int64, total: Int64)
      /// Unpacked and checked against Swirl's key.
      case preparing(Double)
      /// Waits for an answer. It's also installed when Swirl quits.
      case ready
      case installing
    }

    var version: String
    var stage = Stage.found
    /// What's new, in Markdown.
    var notes: String?
    /// Where to get it, when it can't install itself.
    var download: URL?
  }

  /// What the window says besides an update's progress.
  enum Answer: Equatable {
    case checking
    case current
    case failed(title: String, message: String)
  }

  /// Whether updates can install themselves, which takes a signing key.
  let installsUpdates: Bool
  private(set) var available: AvailableUpdate?
  private(set) var answer: Answer?
  private(set) var lastCheck: Date?
  var isChecking: Bool { answer == .checking }

  var checksAutomatically: Bool {
    didSet {
      updater?.automaticallyChecksForUpdates = checksAutomatically
      if !installsUpdates { scheduleChecks() }
    }
  }
  /// Downloads a new version as soon as it's found. Installing it is still asked, or happens when Swirl quits.
  var downloadsAutomatically: Bool {
    didSet {
      UserDefaults.standard.set(downloadsAutomatically, forKey: Self.downloadsKey)
      if downloadsAutomatically, available?.stage == .found { download() }
    }
  }

  @ObservationIgnored private let relay = UpdateDelegate()
  @ObservationIgnored private var updater: SPUUpdater?
  @ObservationIgnored private lazy var window = UpdateWindow(updates: self)
  /// The project on GitHub, such as "owner/name".
  @ObservationIgnored private let repository: String
  @ObservationIgnored private var scheduled: Task<Void, Never>?
  private static let logger = Logger(subsystem: "Swirl", category: "Updates")
  private static let lastCheckKey = "lastReleaseCheck"
  private static let downloadsKey = "downloadsUpdatesAutomatically"
  /// The same as `SUScheduledCheckInterval` in Info.plist.
  private static let interval: TimeInterval = 60 * 60

  // What someone asked for, and what Sparkle waits for.

  /// Someone chose Check for Updates and gets an answer in any case.
  @ObservationIgnored private var isAsked = false
  /// Someone chose Update, so it's downloaded without another question.
  @ObservationIgnored private var isWanted = false
  /// Its download was stopped, so it doesn't start by itself again.
  @ObservationIgnored private var stoppedVersion: String?
  @ObservationIgnored private var cancel: (() -> Void)?
  @ObservationIgnored private var offerReply: ((SPUUserUpdateChoice) -> Void)?
  @ObservationIgnored private var installReply: ((SPUUserUpdateChoice) -> Void)?
  /// Asks once Swirl is in front again.
  @ObservationIgnored private var asksLater = false
  @ObservationIgnored private var activation: (any NSObjectProtocol)?

  override init() {
    let info = Bundle.main.infoDictionary ?? [:], defaults = UserDefaults.standard
    installsUpdates = Self.canInstall(feed: info["SUFeedURL"] as? String, publicKey: info["SUPublicEDKey"] as? String)
    repository = info["UpdateRepository"] as? String ?? ""
    // Up to version 0.20 it was Sparkle's own setting.
    downloadsAutomatically = defaults.object(forKey: Self.downloadsKey) as? Bool ?? defaults.bool(forKey: "SUAutomaticallyUpdate")
    checksAutomatically = true
    super.init()
    let updater = SPUUpdater(hostBundle: .main, applicationBundle: .main, userDriver: self, delegate: relay)
    self.updater = updater
    checksAutomatically = updater.automaticallyChecksForUpdates
    defaults.set(downloadsAutomatically, forKey: Self.downloadsKey)
    if updater.automaticallyDownloadsUpdates { updater.automaticallyDownloadsUpdates = false }
    relay.owner = self
    activation = NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
      MainActor.assumeIsolated {
        guard let self, self.asksLater else { return }
        self.ask()
      }
    }
  }

  /// The feed address has an empty repository name until one is set in the build settings.
  nonisolated static func canInstall(feed: String?, publicKey: String?) -> Bool {
    guard let feed, let url = URL(string: feed), url.host() != nil, let publicKey, !publicKey.isEmpty else { return false }
    return !url.path().contains("//")
  }

  /// Checks now and every hour after that, so a new version shows in the sidebar without anyone asking.
  /// Sparkle shows an error if it starts without a feed, so it waits for one.
  func start() {
    guard installsUpdates, let updater else {
      lastCheck = UserDefaults.standard.object(forKey: Self.lastCheckKey) as? Date
      scheduleChecks()
      return
    }
    lastCheck = updater.lastUpdateCheckDate
    do { try updater.start() } catch { return Self.logger.error("Updates can't start: \(String(describing: error), privacy: .public)") }
    if checksAutomatically { updater.checkForUpdatesInBackground() }
  }

  // MARK: What people can do

  /// Checks now and always answers: with the update, that there is none, or why it couldn't check.
  func checkForUpdates() {
    if let available, available.stage != .found { return showWindow() }
    isAsked = true
    answer = .checking
    showWindow()
    if !installsUpdates { Task { await checkReleases() } } else if updater?.canCheckForUpdates == true { updater?.checkForUpdates() }
    // Otherwise it's looking already, and answers then.
  }

  /// The one button there is for an update: it gets it, shows how far it is, or installs it.
  func update() {
    guard let available else { return checkForUpdates() }
    switch available.stage {
    case .found: download()
    case .ready: install()
    case .downloading, .preparing, .installing: showWindow()
    }
  }

  func tryAgain() {
    answer = nil
    if available != nil, !isAsked { update() } else { checkForUpdates() }
  }

  func stopDownload() {
    stoppedVersion = available?.version
    isWanted = false
    let cancel = cancel
    self.cancel = nil
    available?.stage = .found
    cancel?()
  }

  func install() {
    guard let reply = installReply else { return }
    installReply = nil
    available?.stage = .installing
    reply(.install)
  }

  func skip() {
    let reply = offerReply
    offerReply = nil
    available = nil
    closeWindow()
    reply?(.skip)
  }

  func showWindow() {
    asksLater = false
    NSApp.activate()
    window.show()
  }

  /// "Later", and the window's own close button.
  func closeWindow() {
    window.close()
    windowClosed()
  }

  fileprivate func windowClosed() {
    if answer == .checking { cancel?() }
    answer = nil
    isAsked = false
    let reply = offerReply
    offerReply = nil
    reply?(.dismiss)
  }

  private func download() {
    guard var update = available else { return }
    guard installsUpdates else {
      if let download = update.download { NSWorkspace.shared.open(download) }
      return closeWindow()
    }
    stoppedVersion = nil
    isWanted = true
    answer = nil
    update.stage = .downloading(received: 0, total: 0)
    available = update
    if let reply = offerReply {
      offerReply = nil
      reply(.install)
    } else if updater?.canCheckForUpdates == true {
      // Asks the feed once more, so that it's always the newest one.
      updater?.checkForUpdates()
    }
    // Otherwise it's looking right now, and goes on once it has found it.
  }

  /// Says that it's ready, once, and not to someone who's in another app or watches a film.
  private func ask() {
    let isWatching = NSApp.keyWindow?.styleMask.contains(.fullScreen) == true && NSApp.keyWindow?.identifier?.rawValue.hasPrefix("main") != true
    guard NSApp.isActive, !isWatching else {
      asksLater = true
      if !NSApp.isActive { NSApp.requestUserAttention(.informationalRequest) }
      return
    }
    showWindow()
  }

  private func fail(_ title: String, _ message: String) {
    answer = .failed(title: title, message: message)
    showWindow()
  }

  // MARK: GitHub releases

  private var installed: (version: String, build: Int) {
    let info = Bundle.main.infoDictionary ?? [:]
    return (info["CFBundleShortVersionString"] as? String ?? "0", Int(info["CFBundleVersion"] as? String ?? "") ?? 0)
  }
  var installedVersion: String { installed.version }

  /// Looks every hour while the app is open. Only an answer someone asked for opens the window.
  private func scheduleChecks() {
    scheduled?.cancel()
    guard checksAutomatically, !repository.isEmpty else { return }
    scheduled = Task { [weak self] in
      while !Task.isCancelled {
        await self?.checkReleases()
        try? await Task.sleep(for: .seconds(Self.interval))
      }
    }
  }

  private func checkReleases() async {
    let result: Result<AppRelease, any Error>
    do { result = .success(try await ReleaseChecker.newest(in: repository, file: ".dmg")) } catch { result = .failure(error) }
    switch result {
    case .success(let release):
      lastCheck = .now
      UserDefaults.standard.set(lastCheck, forKey: Self.lastCheckKey)
      let installed = installed
      if release.isNewer(than: installed.version, build: installed.build) {
        available = AvailableUpdate(version: release.version, download: release.download)
        if isAsked { answer = nil }
      } else {
        available = nil
        if isAsked { answer = .current }
      }
    case .failure(let error):
      Self.logger.error("Couldn't check for updates: \(String(describing: error), privacy: .public)")
      if isAsked { failedToCheck(error) }
    }
  }

  private func failedToCheck(_ error: any Error) {
    fail(
      String(localized: "Couldn’t Check for Updates"),
      Self.isOffline(error)
        ? String(localized: "Check your internet connection and try again.")
        : String(localized: "Swirl’s releases couldn’t be reached. Try again later."))
  }

  private static func isOffline(_ error: any Error) -> Bool {
    let errors = sequence(first: error as NSError) { $0.userInfo[NSUnderlyingErrorKey] as? NSError }
    let codes: [URLError.Code] = [.notConnectedToInternet, .networkConnectionLost, .cannotFindHost, .cannotConnectToHost, .timedOut, .dataNotAllowed]
    return errors.contains { $0.domain == NSURLErrorDomain && codes.map(\.rawValue).contains($0.code) }
  }

  fileprivate func finishedCheck() {
    lastCheck = updater?.lastUpdateCheckDate
    // Someone asked while it was only looking in the background, which says nothing if it fails.
    let waits = answer == .checking || (isWanted && available?.stage == .downloading(received: 0, total: 0))
    if waits, updater?.canCheckForUpdates == true { updater?.checkForUpdates() }
  }
}

// MARK: Sparkle's steps

extension UpdateController: SPUUserDriver {
  func show(_ request: SPUUpdatePermissionRequest, reply: @escaping (SUUpdatePermissionResponse) -> Void) {
    reply(SUUpdatePermissionResponse(automaticUpdateChecks: true, sendSystemProfile: false))
  }

  func showUserInitiatedUpdateCheck(cancellation: @escaping () -> Void) { cancel = cancellation }

  func showUpdateFound(with item: SUAppcastItem, state: SPUUserUpdateState, reply: @escaping (SPUUserUpdateChoice) -> Void) {
    cancel = nil
    lastCheck = .now
    var update = AvailableUpdate(version: item.displayVersionString, notes: item.itemDescription)
    // It was downloaded before and only waits for Swirl to quit.
    if state.stage == .installing {
      update.stage = .ready
      (available, answer, installReply) = (update, nil, reply)
      return isWanted ? install() : ask()
    }
    if isWanted || (downloadsAutomatically && !isAsked && stoppedVersion != update.version) {
      update.stage = .downloading(received: 0, total: 0)
      (available, answer) = (update, nil)
      reply(.install)
    } else if isAsked {
      (available, answer, offerReply) = (update, nil, reply)
    } else {
      // The sidebar says so. Nothing is kept open meanwhile, so that an even newer one is found as well.
      available = update
      reply(.dismiss)
    }
  }

  // They're in the feed itself.
  func showUpdateReleaseNotes(with downloadData: SPUDownloadData) {}
  func showUpdateReleaseNotesFailedToDownloadWithError(_ error: any Error) {}

  func showUpdateNotFoundWithError(_ error: any Error, acknowledgement: @escaping () -> Void) {
    cancel = nil
    isWanted = false
    available = nil
    if isAsked { answer = .current }
    acknowledgement()
  }

  func showUpdaterError(_ error: any Error, acknowledgement: @escaping () -> Void) {
    Self.logger.error("The update failed: \(String(describing: error), privacy: .public)")
    let wasUpdating = available.map { $0.stage != .found } ?? false
    cancel = nil
    installReply = nil
    available?.stage = .found
    if isWanted || wasUpdating {
      // One that began by itself is tried again at the next check, and only says so if it's looked at.
      if isWanted || window.isOpen {
        fail(
          String(localized: "Couldn’t Update Swirl"),
          Self.isOffline(error) ? String(localized: "Check your internet connection and try again.") : error.localizedDescription)
      }
    } else if isAsked {
      failedToCheck(error)
    }
    isWanted = false
    acknowledgement()
  }

  func showDownloadInitiated(cancellation: @escaping () -> Void) {
    cancel = cancellation
    available?.stage = .downloading(received: 0, total: 0)
  }

  func showDownloadDidReceiveExpectedContentLength(_ expectedContentLength: UInt64) {
    guard case .downloading(let received, _) = available?.stage else { return }
    available?.stage = .downloading(received: received, total: Int64(expectedContentLength))
  }

  func showDownloadDidReceiveData(ofLength length: UInt64) {
    guard case .downloading(let received, let total) = available?.stage else { return }
    available?.stage = .downloading(received: received + Int64(length), total: total)
  }

  func showDownloadDidStartExtractingUpdate() {
    cancel = nil
    available?.stage = .preparing(0)
  }

  func showExtractionReceivedProgress(_ progress: Double) { available?.stage = .preparing(progress) }

  func showReady(toInstallAndRelaunch reply: @escaping (SPUUserUpdateChoice) -> Void) {
    isWanted = false
    installReply = reply
    available?.stage = .ready
    ask()
  }

  func showInstallingUpdate(withApplicationTerminated applicationTerminated: Bool, retryTerminatingApplication: @escaping () -> Void) {
    available?.stage = .installing
  }

  func showUpdateInstalledAndRelaunched(_ relaunched: Bool, acknowledgement: @escaping () -> Void) { acknowledgement() }

  func showUpdateInFocus() { showWindow() }

  /// The end of it, whatever happened.
  func dismissUpdateInstallation() {
    cancel = nil
    offerReply = nil
    installReply = nil
    switch available?.stage {
    case .downloading, .preparing: if !isWanted { available?.stage = .found }
    default: break
    }
  }
}

/// Receives Sparkle's other callbacks, which arrive on the main thread.
private final class UpdateDelegate: NSObject, SPUUpdaterDelegate {
  weak var owner: UpdateController?

  func updater(_ updater: SPUUpdater, didFinishUpdateCycleFor updateCheck: SPUUpdateCheck, error: (any Error)?) {
    owner?.finishedCheck()
  }
}

extension UpdateController.AvailableUpdate {
  /// How much of the bar is full, or nil while that isn't known.
  var fraction: Double? {
    switch stage {
    case .found: 0
    case .downloading(let received, let total): total > 0 ? min(Double(received) / Double(total), 1) : nil
    case .preparing(let progress): progress > 0 ? min(progress, 1) : nil
    case .ready: 1
    case .installing: nil
    }
  }

  /// "12.3 MB of 26.6 MB", while there's something to count.
  var amount: String? {
    guard case .downloading(let received, let total) = stage else { return nil }
    if total > 0 { return String(localized: "\(Format.bytes(min(received, total))) of \(Format.bytes(total))") }
    return received > 0 ? Format.bytes(received) : nil
  }

  var isMoving: Bool {
    switch stage {
    case .downloading, .preparing, .installing: true
    case .found, .ready: false
    }
  }

  var title: String {
    switch stage {
    case .found: String(localized: "Update Available")
    case .downloading: String(localized: "Downloading Update")
    case .preparing: String(localized: "Preparing Update")
    case .ready: String(localized: "Ready to Install")
    case .installing: String(localized: "Installing Update")
    }
  }
}
