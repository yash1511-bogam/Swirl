import SwiftUI
import TorrentEngine

/// The app's scenes. Its program starts in `SwirlLauncher`, which takes the library first.
struct SwirlApp: App {
  @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

  var body: some Scene {
    Window("Swirl", id: "main") {
      MainWindow()
        // While a paired server is shown, its feeds, downloads and cloud instead of this Mac's: ServerShown.swift.
        .serverShown(feeds: appDelegate.feeds, media: appDelegate.media, cloud: appDelegate.cloud, uploads: appDelegate.uploads, sync: appDelegate.sync)
        .environment(appDelegate.store)
        .environment(appDelegate.settings)
        .environment(appDelegate.feeds)
        .environment(appDelegate.media)
        .environment(appDelegate.web)
        .environment(appDelegate.cloud)
        .environment(appDelegate.uploads)
        .environment(appDelegate.sync)
        .environment(appDelegate.updates)
        .captureWindowRouter(appDelegate.router)
        .lockable(appDelegate.lock)
        // What SSH servers ask while signing in, such as a code.
        .shellQuestions()
    }
    .defaultSize(width: 1180, height: 700)
    .windowToolbarStyle(.unified)
    .commands {
      TransferCommands(
        store: appDelegate.store, settings: appDelegate.settings, router: appDelegate.router, updates: appDelegate.updates)
      WhenDoneCommands(whenDone: appDelegate.whenDone)
      // Feeds and rules from and to files, and the parts of the Feeds view: FeedCommands.swift.
      FeedCommands(feeds: appDelegate.feeds, store: appDelegate.store, router: appDelegate.router)
      #if DEBUG
      DeveloperCommands(dockProgress: appDelegate.dockProgress, session: appDelegate.store.session)
      #endif
    }

    Window("Mini Transfers", id: "mini") {
      MiniTransfersPanel()
        .environment(appDelegate.store)
        .environment(appDelegate.media)
        .environment(appDelegate.cloud)
        .environment(appDelegate.settings)
        .lockable(appDelegate.lock)
    }
    .windowStyle(.hiddenTitleBar)
    .windowLevel(.floating)
    .windowResizability(.contentSize)
    .windowBackgroundDragBehavior(.enabled)
    .defaultLaunchBehavior(.suppressed)
    .restorationBehavior(.disabled)
    .defaultPosition(.topTrailing)
    // Window › Mini Transfers is defined in TransferCommands, with its shortcut.
    .commandsRemoved()

    Window("Swirl Help", id: "help") {
      HelpView()
        .groupedWithMainWindow()
    }
    .windowResizability(.contentMinSize)
    .defaultSize(width: 480, height: 640)
    .defaultLaunchBehavior(.suppressed)
    .restorationBehavior(.disabled)
    .commandsRemoved()

    WindowGroup("Player", id: "player", for: StreamRequest.self) { $request in
      if let request {
        PlayerView(request: request)
          .serverShown(feeds: appDelegate.feeds, media: appDelegate.media, cloud: appDelegate.cloud, uploads: appDelegate.uploads)
          .environment(appDelegate.store)
          .environment(appDelegate.media)
          .lockable(appDelegate.lock)
        .environment(appDelegate.cloud)
      }
    }
    .defaultSize(width: 960, height: 560)
    .restorationBehavior(.disabled)

    // A regular window rather than a `Settings` scene, which forces the old preferences toolbar.
    // ⌘, and the app menu's Settings item are defined in TransferCommands.
    Window("Settings", id: "settings") {
      SettingsView(notifier: appDelegate.notifier, router: appDelegate.router)
        .environment(appDelegate.store)
        .environment(appDelegate.updates)
        .environment(appDelegate.settings)
        .environment(appDelegate.cloud)
        .environment(appDelegate.sleepPrevention)
        .environment(appDelegate.deviceWatcher)
        .environment(appDelegate.whenDone)
        .environment(appDelegate.route)
        .environment(appDelegate.backups)
        .environment(appDelegate.watched)
        // The rules of categories can choose by feed.
        .environment(appDelegate.feeds)
        .environment(appDelegate.lock)
        .lockable(appDelegate.lock)
        .groupedWithMainWindow()
    }
    .windowToolbarStyle(.unified)
    .windowResizability(.contentSize)
    .defaultLaunchBehavior(.suppressed)
    .restorationBehavior(.disabled)
    .commandsRemoved()
  }
}

extension View {
  /// Hands the scene's `openWindow` action to AppKit-side controllers.
  func captureWindowRouter(_ router: WindowRouter) -> some View {
    modifier(WindowRouterCapture(router: router))
  }
}

private struct WindowRouterCapture: ViewModifier {
  @Environment(\.openWindow) private var openWindow
  let router: WindowRouter

  func body(content: Content) -> some View {
    content.onAppear {
      router.openWindow = openWindow
    }
  }
}

/// Owns the windows and every app-lifetime integration (Dock, menu bar, Live Activity, updates). The engine, the stores,
/// notifications, widgets and the command queue used by widgets, controls and Shortcuts are `SwirlHost`'s, which Swirl's
/// background part runs the same way while the app is closed.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
  /// The engine and every store (SwirlHost.swift).
  let host: SwirlHost
  var settings: AppSettings { host.settings }
  /// Covers the windows until the person shows it's them, when they turned that on.
  let lock: AppLock
  var store: TorrentStore { host.store }
  var feeds: FeedStore { host.feeds }
  var media: MediaStore { host.media }
  /// Ordinary downloads from the web.
  var web: WebDownloadStore { host.web }
  var cloud: CloudStore { host.cloud }
  var uploads: CloudUploads { host.uploads }
  /// Folders kept in step with cloud folders.
  var sync: CloudSync { host.sync }
  /// Backups of the library, automatic copies, moving in from other apps and repairs.
  var backups: BackupStore { host.backups }
  /// Folders that Swirl adds torrent files and magnet links from.
  var watched: WatchedFolderStore { host.watched }
  /// Which way traffic goes.
  var route: RouteStore { host.route }
  let router = WindowRouter()
  private let windowGroup = WindowGrouping.shared
  let dockProgress = DockProgressController()
  var notifier: CompletionNotifier { host.notifier }
  let updates = UpdateController()
  /// Keeps the Mac awake while something really moves.
  var sleepPrevention: SleepPrevention { host.sleepPrevention }
  /// Tells the engine what the conditions ask about: power, heat, the Wi-Fi and the time without use.
  var deviceWatcher: DeviceWatcher { host.deviceWatcher }
  /// Quits, sleeps or shuts down once everything is done, if the person chose that this time. It goes by the same list of
  /// work that keeps the Mac awake.
  private(set) lazy var whenDone = WhenDone(store: store, work: sleepPrevention.work)
  private lazy var liveActivity = LiveActivityController(lock: lock) { [weak self] action, server in
    guard let self else { return }
    switch action {
    case .pauseAll, .resumeAll:
      let pauses = action == .pauseAll
      // On what the card showed: this Mac's own transfers, also while the window shows a server, or the paired server it followed,
      // with this Mac's connection there. That's the one the window shows, or was a moment ago.
      guard let server else { return pauses ? host.pauseEverything() : host.resumeEverything() }
      Task { @MainActor in
        do { try await self.serverWidgets.perform(ServerOrder(server: server, command: pauses ? .pauseAll : .resumeAll)) } catch {
          self.store.servers?.links.first { $0.id == server }?.report(error)
        }
      }
    case .open: router.showMainWindow()
    }
  }
  /// Widgets, controls, Shortcuts, the Live Activity and the Share menu for paired servers, which only the app reaches: the
  /// background part answers devices, but isn't one (ServerWidgets.swift).
  private let serverWidgets = ServerWidgets(device: String(localized: "This Mac"))
  private lazy var statusMenu = StatusItemMenu(store: store, settings: settings, router: router, updates: updates)
  private var statusItem: StatusItemController?
  private var isTerminating = false
  #if DEBUG
  private var debugAutomation: DebugAutomation?
  #endif

  override init() {
    // The library is this process's already: SwirlLauncher took it.
    host = SwirlHost(role: .app)
    lock = AppLock(settings: host.settings)
    // Paired servers whose transfers the window can show instead of this Mac's (RemoteServers.swift). The store keeps them. Only
    // the app is a device; the background part only answers devices.
    _ = RemoteServers(store: host.store, folder: AppFolder.library.appending(path: "Remote Servers", directoryHint: .isDirectory))
    super.init()
  }

  private var launchedAsLoginItem = false

  func applicationWillFinishLaunching(_ notification: Notification) {
    // Before the main window opens. It may have been left open the last time.
    UserDefaults.standard.set(false, forKey: MainWindow.inspectorKey)
    let event = NSAppleEventManager.shared().currentAppleEvent
    launchedAsLoginItem =
      event?.eventID == AEEventID(kAEOpenApplication)
      && event?.paramDescriptor(forKeyword: AEKeyword(keyAEPropData))?.enumCodeValue == OSType(keyAELaunchedAsLogInItem)
    // Before the main window opens, so that it opens behind the film.
    if !launchedAsLoginItem { FirstLaunchIntro.shared.playIfNew(router: router) }
  }

  func applicationDidFinishLaunching(_ notification: Notification) {
    settings.applyAppearance()
    host.onStatus = { [weak self] update, active in self?.refreshStatus(update, active: active) }
    host.onFinished = { [weak self] in self?.liveActivity.completed() }
    host.onShow = { [weak self] showing in self?.show(showing) }
    host.onOpen = { [weak self] id in
      if let id { self?.store.select(TorrentID(rawValue: id)) }
      self?.takeShared()
      self?.router.showMainWindow()
    }
    host.onPaste = { [weak self] in
      self?.router.showMainWindow()
      self?.store.paste()
    }
    // Paired devices control what this Mac does, while remote control is on (RemoteControl.swift).
    host.add(RemoteControl.shared)
    host.start()
    // What finishes or stops on a paired server tells here too, while Swirl runs (ServerMirror.swift).
    store.servers?.onServerEvent = { [weak self] link, event in
      guard let self, let notice = ServerNotice(event.topic, event.value, server: link.name) else { return }
      switch notice.kind {
      case .finished:
        if settings.notifyOnCompletion { notifier.post(title: String(localized: "Download Complete"), body: notice.name, sound: settings.playCompletionSound) }
      case .failed:
        if settings.notifyOnErrors { notifier.post(title: String(localized: "“\(notice.name)” Stopped"), body: notice.reason, sound: false) }
      case .uploaded(let count):
        // As for this Mac's own uploads (SwirlHost.swift).
        if settings.notifyOnCompletion { notifier.post(title: UploadNotice.title(count: count), body: notice.name, sound: settings.playCompletionSound) }
      }
    }
    store.servers?.start()
    if let servers = store.servers {
      serverWidgets.onOpen = { [weak self] _, id in
        if let id { self?.store.select(TorrentID(rawValue: id)) }
        self?.router.showMainWindow()
      }
      serverWidgets.onFollow = { [weak self] followed in
        guard let self else { return }
        liveActivity.follow(followed, isEnabled: settings.showLiveActivity)
      }
      serverWidgets.start(servers)
    }
    updates.start()
    whenDone.start()
    // macOS forgets the background part when the app moves; the person's choice stays.
    BackgroundWork.reconcile(with: settings)

    #if DEBUG
    debugAutomation = DebugAutomation(store: store, settings: settings, router: router, feeds: feeds, updates: updates, liveActivity: liveActivity)
    #endif
    updateStatusItem()
    observeMenuBarPreference()

    // Make sure the main window appears on a normal launch. At login, Swirl starts
    // quietly in the menu bar instead.
    if !launchedAsLoginItem {
      Task { @MainActor [weak self] in
        try? await Task.sleep(for: .milliseconds(300))
        guard let self, !self.router.hasMainWindow else { return }
        self.router.showMainWindow()
      }
    }
  }

  func application(_ application: NSApplication, open urls: [URL]) {
    FirstLaunchIntro.shared.close()
    // A widget's link names the place it showed: this Mac, or a paired server.
    for url in urls { store.servers?.show(forLink: url) }
    takeShared()
    store.open(urls)
    router.showMainWindow()
  }

  func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
    // Keep transferring in the background; the menu bar item and Dock stay available.
    false
  }

  func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
    if !flag { router.showMainWindow() }
    return true
  }

  func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
    guard !isTerminating else { return .terminateLater }
    isTerminating = true
    // Quitting looks instant; saving finishes out of sight.
    for window in NSApp.windows where window.isVisible { window.orderOut(nil) }
    statusItem?.remove()
    statusItem = nil
    // Widgets keep what they showed of servers, as of now, and what's asked of a server waits for the app.
    serverWidgets.pause()
    liveActivity.remove()
    dockProgress.update(.idle)
    whenDone.stop()
    // With "Keep working in the background" on, the background part takes the library over once this process has ended.
    let host = self.host
    Task {
      await host.shutdown()
      NSApp.reply(toApplicationShouldTerminate: true)
    }
    return .terminateLater
  }

  // MARK: Updates

  /// The Dock, the menu bar and the Live Activity, after every update. The widgets are the host's.
  private func refreshStatus(_ update: SessionUpdate, active: ActiveTransfers) {
    dockProgress.update(settings.showDockProgress && !active.isEmpty ? .transferring(fraction: active.progress) : .idle)
    let rates = hereRates
    statusItem?.update(downloadRate: rates.download, uploadRate: rates.upload)
    liveActivity.update(active, uploadRate: update.statistics.uploadRate, isEnabled: settings.showLiveActivity)
  }

  /// This Mac's own speeds, which the menu bar tells also while a paired server is shown: the store's are then the server's.
  private var hereRates: (download: Double, upload: Double) {
    let statistics = store.localUpdate?.statistics ?? store.statistics
    return (statistics.downloadRate + media.downloadRate + web.downloadRate, statistics.uploadRate)
  }

  /// What a notification asked for, in the main window.
  private func show(_ showing: SwirlHost.Showing) {
    switch showing {
    case .transfer(let id): if let id { store.select(id) }
    case .media: store.sidebarSelection = .media
    case .cloud(let location): store.show(location)
    }
    router.showMainWindow()
  }

  /// What the Share menu left for the app: torrent files, links, films and songs, each where it was meant to go (ServerWidgets.swift).
  private func takeShared() {
    let media = store.receive(SharedInbox.take())
    if !media.isEmpty { store.share(media, moving: true) }
  }

  // MARK: Menu bar

  private func updateStatusItem() {
    if settings.showMenuBarItem, statusItem == nil {
      let view = MenuBarPopoverView(router: router, lock: lock, close: { [weak self] in self?.statusItem?.closePopover() })
        .environment(store)
        .environment(settings)
        .environment(media)
        .environment(cloud)
      statusItem = StatusItemController(content: view, menu: { [statusMenu] in statusMenu.makeMenu() })
      let rates = hereRates
      statusItem?.update(downloadRate: rates.download, uploadRate: rates.upload)
    } else if !settings.showMenuBarItem, let item = statusItem {
      item.remove()
      statusItem = nil
    }
  }

  private func observeMenuBarPreference() {
    withObservationTracking {
      _ = settings.showMenuBarItem
      _ = settings.alternativeSpeedsEnabled
    } onChange: { [weak self] in
      Task { @MainActor in
        self?.updateStatusItem()
        self?.observeMenuBarPreference()
      }
    }
  }
}
