import AppKit
import TorrentEngine
import notify

/// Swirl without windows, while "Keep working in the background" is on. launchd starts it at login and keeps it running
/// (`Background/app.bitrig.swirl.background.plist`). It's Swirl's own program, so it has the app's sandbox, settings, keychain
/// and folders, and it runs the same engine and stores (`SwirlHost`) whenever no app is open. The moment an app opens, it saves,
/// gives the library back and ends; launchd starts it again, and then it waits until the app quits.
///
/// It never makes an `NSApplication`, so it has no Dock icon, no menu bar item and no windows, and Launch Services doesn't take
/// it for a running Swirl: opening Swirl starts the app.
@MainActor
enum BackgroundAgent {
  /// Kept for as long as the process runs.
  private static var current: BackgroundRun?

  /// Whether launchd started this process as the background part.
  static var isRequested: Bool {
    CommandLine.arguments.dropFirst().contains(BackgroundWork.argument)
      || ProcessInfo.processInfo.environment["XPC_SERVICE_NAME"] == BackgroundWork.label
  }

  static func run() -> Never {
    let agent = BackgroundRun()
    current = agent
    agent.begin()
    // Main-actor work comes through the main run loop, which a port keeps from returning at once.
    RunLoop.main.add(Port(), forMode: .default)
    while true { _ = RunLoop.main.run(mode: .default, before: .distantFuture) }
  }
}

/// One run of the background part, from its start to the hand-over or the end of the session.
@MainActor
private final class BackgroundRun {
  private let library = AppFolder.library
  private var host: SwirlHost?
  private var claim: FolderLock?
  private var isEnding = false
  private var signals: [any DispatchSourceSignal] = []
  private var handOverToken: Int32 = 0
  /// What notifications and widgets asked the app's window for. The app finds it in the command queue once it has the library.
  private var forApp: [SharedCommand] = []
  /// The build this process started from. An update puts another one in its place.
  private let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String

  func begin() {
    // Logging out, Login Items and unregistering end it with SIGTERM: it saves first, as the app does when it quits.
    for number in [SIGTERM, SIGINT, SIGHUP] {
      signal(number, SIG_IGN)
      let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
      source.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.end() } }
      source.resume()
      signals.append(source)
    }
    // Before it takes the library, so that no request is missed. The app's lock says the same in any case.
    _ = notify_register_dispatch(BackgroundWork.handOverNotification, &handOverToken, .main) { [weak self] _ in
      MainActor.assumeIsolated { self?.appMayHaveOpened() }
    }
    Task { await claimAndRun() }
  }

  private func claimAndRun() async {
    // Still registered although it's off, as when taking it away failed: this takes it away for good.
    guard UserDefaults.standard.bool(forKey: BackgroundWork.settingKey) else {
      BackgroundWork.logger.info("Keep working in the background is off")
      _ = BackgroundWork.turn(false)
      exit(0)
    }
    let lock: FolderLock
    do {
      lock = try await LibraryHandOver.claimForBackground(in: library)
    } catch {
      BackgroundWork.logger.error("Couldn't lock the library: \(error.kindForLog, privacy: .public)")
      // launchd starts it again at once, so it waits to not try too often.
      try? await Task.sleep(for: .seconds(60))
      exit(1)
    }
    claim = lock
    // An update put another build in this one's place while it waited: the new one opens the library, as the new app does.
    guard !isEnding, !WidgetProcess.isReplaced(running: build, bundle: Bundle.main.bundleURL) else { return end() }
    let host = SwirlHost(role: .background)
    host.onShow = { [weak self] showing in self?.show(showing) }
    host.onOpen = { [weak self] id in self?.openApp(with: .open(id)) }
    host.onPaste = { [weak self] in self?.openApp(with: .addFromClipboard) }
    self.host = host
    // The same server as in the app, so paired devices reach Swirl while it's closed. Pairing only opens in the app.
    host.add(RemoteControl.shared)
    host.start()
    BackgroundWork.logger.info("Working in the background")
    // An app may have opened while this started.
    appMayHaveOpened()
    watchForUpdates()
  }

  /// An app asked, or may have opened without asking: its lock says whether one is open.
  private func appMayHaveOpened() {
    guard host != nil, !isEnding, LibraryHandOver.appIsOpen(in: library) else { return }
    BackgroundWork.logger.info("Giving the library to the app")
    end()
  }

  /// Saves, gives the library back and ends.
  private func end() {
    guard !isEnding else { return }
    isEnding = true
    Task {
      await host?.shutdown()
      // This process takes no more commands, so these wait in the queue for the app.
      for command in forApp { SharedCommands.send(command) }
      claim?.release()
      exit(0)
    }
  }

  /// There's no window here: the app opens, takes the library over, and shows what was asked for.
  private func show(_ showing: SwirlHost.Showing) {
    switch showing {
    case .transfer(let id): openApp(with: .open(id?.rawValue))
    case .media, .cloud: openApp(with: .open(nil))
    }
  }

  private func openApp(with command: SharedCommand) {
    if forApp.count < 20 { forApp.append(command) }
    let configuration = NSWorkspace.OpenConfiguration()
    configuration.activates = true
    NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: configuration) { _, error in
      if let error { BackgroundWork.logger.error("Couldn't open the app: \(error.kindForLog, privacy: .public)") }
    }
  }

  /// After an update, the program that runs is no longer the one installed. It ends, and launchd starts the new one.
  private func watchForUpdates() {
    Task { [weak self] in
      while true {
        try? await Task.sleep(for: .seconds(60))
        guard let self, !self.isEnding else { return }
        if WidgetProcess.isReplaced(running: self.build, bundle: Bundle.main.bundleURL) { return self.end() }
      }
    }
  }
}
