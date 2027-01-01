import AppKit
import Observation
import TorrentEngine

/// Something that runs with the engine wherever it runs, in the app or in the background part, and ends with it. Remote
/// control's server belongs here: whichever process holds the library answers the paired devices.
@MainActor
protocol HostedService: AnyObject {
  func start(in host: SwirlHost)
  func stop() async
  /// What the stores' hooks told the host, for a service that passes it on (HostedServices.swift).
  func observe(_ event: HostEvent)
}

/// Everything that does Swirl's work on a Mac: the engine, every store, and what they tell the system (notifications, widgets,
/// keeping the Mac awake, commands from widgets, controls and Shortcuts). The app (`AppDelegate`) runs it with its windows, the
/// background part (`BackgroundAgent`) without, and never both at once: whoever runs it holds the library (`LibraryHandOver`).
@MainActor
final class SwirlHost {
  /// Which of the two runs it.
  enum Role { case app, background }

  /// What someone asked to see, from a notification.
  enum Showing {
    case transfer(TorrentID?)
    case media
    case cloud(CloudLocation)
  }

  let role: Role
  let settings: AppSettings
  let store: TorrentStore
  let feeds: FeedStore
  let media: MediaStore
  /// Ordinary downloads from the web.
  let web: WebDownloadStore
  let cloud: CloudStore
  let uploads: CloudUploads
  /// Folders kept in step with cloud folders.
  let sync: CloudSync
  /// Backups of the library, automatic copies, moving in from other apps and repairs.
  let backups: BackupStore
  /// Folders that Swirl adds torrent files and magnet links from, and what makes it look into them at once.
  let watched: WatchedFolderStore
  private(set) lazy var folderWatcher = FolderWatcher(watched: watched)
  /// Which way traffic goes. Made before the session, so that nothing connects before the person's choice applies.
  let route: RouteStore
  let notifier = CompletionNotifier()
  /// Keeps the Mac awake while something really moves.
  private(set) lazy var sleepPrevention = SleepPrevention(store: store, settings: settings)
  /// Tells the engine what the conditions ask about: power, heat, the Wi-Fi and the time without use.
  private(set) lazy var deviceWatcher = DeviceWatcher(store: store, settings: settings)
  /// What runs with the engine and ends with it (see `HostedService`).
  private(set) var services: [any HostedService] = []

  /// The app's: the Dock, the menu bar and the Live Activity follow every update.
  var onStatus: ((SessionUpdate, ActiveTransfers) -> Void)?
  /// Something finished, which the Live Activity shows for a moment.
  var onFinished: (() -> Void)?
  /// Shows what was asked for: the app in its window, the background part by opening the app.
  var onShow: ((Showing) -> Void)?
  /// A widget, control or Shortcut asked for the window, at a transfer or not.
  var onOpen: ((String?) -> Void)?
  /// Adds the copied link, in the window: only an app that's in front may ask about it.
  var onPaste: (() -> Void)?

  private let widgets = WidgetBridge()
  private var commands: CommandObserver?
  private var isRunning = false
  /// Every transfer there is, to notice when one was removed.
  private var known: Set<String> = []
  private var configurationPush: Task<Void, Never>?
  private var lastUpdate: SessionUpdate?
  private var lastUploads: [TorrentID: Date] = [:]
  private var uploadExpiry: Task<Void, Never>?
  private static let uploadHold: TimeInterval = 10

  /// Opens the library, which this process must hold already.
  init(role: Role) {
    self.role = role
    FolderAccess.restoreAccess()
    // What a restore brought for the settings and the feeds goes in place before anything reads them.
    BackupStore.applyPending(in: AppFolder.library)
    let settings = AppSettings()
    let support = AppFolder.library
    route = RouteStore(settings: settings, vaultURL: support.appending(path: "Proxy Passwords.vault"))
    let session = TorrentSession(
      configuration: settings.sessionConfiguration, databaseURL: support.appending(path: "Library.sqlite"))
    session.countCloudMemory()
    self.settings = settings
    store = TorrentStore(session: session, settings: settings)
    feeds = FeedStore(store: store, storageURL: support.appending(path: "Feeds.json"))
    cloud = CloudStore(url: support.appending(path: "Cloud.vault"))
    media = MediaStore(settings: settings, cloud: cloud, storageURL: support.appending(path: "Media.json"))
    uploads = CloudUploads(cloud: cloud, storageURL: support.appending(path: "Uploads.json"))
    sync = CloudSync(cloud: cloud, storageURL: support.appending(path: "Sync.json"))
    web = WebDownloadStore(store: store, cloud: cloud, folder: support.appending(path: "Web Downloads", directoryHint: .isDirectory))
    backups = BackupStore(store: store, feeds: feeds, library: support)
    watched = WatchedFolderStore(store: store, storageURL: support.appending(path: WatchMemory.fileName))
    // This Mac's own conditions, also while a paired server's transfers are shown.
    sync.mayStart = { [store] in store.deviceWaitReason == nil }
    store.media = media
    store.web = web
    store.cloud = cloud
    store.uploads = uploads
    store.sync = sync
  }

  /// Adds something that runs with the engine. It starts at once if the engine runs already.
  func add(_ service: any HostedService) {
    services.append(service)
    if isRunning { service.start(in: self) }
  }

  // MARK: Starting and ending

  /// Starts the engine and every store. Whoever runs it sets the `on…` hooks first.
  func start() {
    guard !isRunning else { return }
    isRunning = true
    settings.onEngineSettingsChange = { [weak self] in self?.scheduleConfigurationPush() }

    store.onUpdate = { [weak self] update in self?.handle(update) }
    store.onCompletion = { [weak self] id, name in
      self?.onFinished?()
      self?.tell(.completed(id, name: name))
      guard let self, self.settings.notifyOnCompletion else { return }
      self.notifier.post(
        title: String(localized: "Download Complete"), body: name, id: id, sound: self.settings.playCompletionSound,
        category: CompletionNotifier.completedCategory)
    }
    store.onFailure = { [weak self] id, name, message in
      self?.tell(.failed(id, name: name, message: message))
      guard let self, self.settings.notifyOnErrors else { return }
      self.notifier.post(title: String(localized: "“\(name)” Stopped"), body: message, id: id, sound: false)
    }
    media.onChange = { [weak self] in
      guard let self else { return }
      self.refreshStatus(self.lastUpdate ?? SessionUpdate(torrents: [], statistics: SessionStatistics()))
    }
    media.onCompletion = { [weak self] item in
      self?.onFinished?()
      self?.tell(.mediaCompleted(item))
      guard let self, self.settings.notifyOnCompletion else { return }
      self.notifier.post(
        title: String(localized: "Download Complete"), body: item.title, mediaID: item.id, sound: self.settings.playCompletionSound)
    }
    media.onFailure = { [weak self] item, message in
      self?.tell(.mediaFailed(item, message: message))
      guard let self, self.settings.notifyOnErrors else { return }
      self.notifier.post(title: String(localized: "“\(item.title)” Stopped"), body: message, mediaID: item.id, sound: false)
    }
    uploads.onFinished = { [weak self] count, name in
      self?.tell(.uploadsFinished(count: count, name: name))
      guard let self, self.settings.notifyOnCompletion else { return }
      self.notifier.post(title: UploadNotice.title(count: count), body: UploadNotice.body(count: count, name: name), sound: self.settings.playCompletionSound)
    }
    web.onChange = media.onChange
    web.onCompletion = { [weak self] download in
      self?.onFinished?()
      self?.tell(.webCompleted(download))
      self?.notifyFinished(download)
    }
    connectWebDownloads()
    widgets.appDidLaunch()
    route.start()
    store.start()
    feeds.start()
    media.start()
    web.start()
    uploads.start()
    sync.start()
    backups.start()
    sleepPrevention.start()
    deviceWatcher.start()
    watched.start()
    folderWatcher.start()

    notifier.configure()
    notifier.onOpen = { [weak self] id in self?.onShow?(.transfer(id)) }
    notifier.onReveal = { [weak self] id in self?.reveal(id) }
    notifier.onOpenMedia = { [weak self] in self?.onShow?(.media) }
    notifier.onRevealMedia = { [weak self] id in
      // Web downloads are told of the same way as video and audio.
      if self?.web.reveal(id: id) != true { self?.media.reveal(id: id) }
    }
    // What a category does once a transfer is finished: tell the person, and run a Shortcut without bringing it forward.
    store.categories.onNotify = { [weak self] title, body, id in self?.notifier.post(title: title, body: body, id: id, sound: false) }
    watched.onProblem = { [weak self] title, body in self?.notifier.post(title: title, body: body, sound: false) }
    store.categories.onAutomation = { request, name in
      guard let url = CategoryStore.shortcutURL(named: name, input: request.content?.path) else { return true }
      let configuration = NSWorkspace.OpenConfiguration()
      configuration.activates = false
      NSWorkspace.shared.open(url, configuration: configuration)
      return true
    }
    media.onRevealCloud = { [weak self] location in self?.onShow?(.cloud(location)) }

    commands = CommandObserver { [weak self] list in self?.execute(list) }
    commands?.drain()
    observeStatusPreferences()
    for service in services { service.start(in: self) }
  }

  /// Saves everything and lets go, when the app quits or the background part gives the library back. Trackers get a moment
  /// at most, so it's quick.
  func shutdown() async {
    guard isRunning else { return }
    isRunning = false
    // Commands that come from now on wait in the queue for whoever runs next.
    commands?.close()
    commands = nil
    widgets.appWillTerminate()
    sleepPrevention.stop()
    deviceWatcher.stop()
    folderWatcher.stop()
    backups.stop()
    // No feed adds anything while the rest saves: what it would add is found again by the next process.
    feeds.shutdown()
    sync.stop()
    media.shutdown()
    for service in services { await service.stop() }
    await web.shutdown()
    await uploads.shutdown()
    await watched.stop()
    await store.session.shutdown()
  }

  // MARK: Updates

  private func handle(_ update: SessionUpdate) {
    // The engine decides when the speed schedule starts and ends; mirror that in the preference.
    let isScheduleActive = update.statistics.isScheduleActive
    if isScheduleActive != lastUpdate?.statistics.isScheduleActive ?? false, isScheduleActive || settings.scheduleEnabled {
      settings.scheduleChangedAlternativeSpeeds(to: isScheduleActive)
    }
    lastUpdate = update
    refreshStatus(update)
    tell(.update(update))
  }

  /// Updates the widgets, and through `onStatus` the Dock, menu bar and Live Activity.
  private func refreshStatus(_ update: SessionUpdate) {
    let active = activeTransfers(in: update.torrents)
    onStatus?(update, active)
    // What's gone isn't offered to be played or shared any more.
    let ids = Set(update.torrents.map(\.id.rawValue) + media.items.map(\.id) + web.downloads.map(\.id))
    if ids != known {
      known = ids
      notifier.tidy(ids)
    }
    widgets.publish(
      update, media: media.items, active: active, alternativeSpeeds: settings.alternativeSpeedsEnabled, includeCompleted: settings.widgetsIncludeCompleted)
  }

  /// What's transferring now. Uploads come and go as peers ask for pieces, so one that just went
  /// quiet still counts for a few seconds, which keeps the icons from flickering.
  private func activeTransfers(in torrents: [TorrentSnapshot]) -> ActiveTransfers {
    let now = Date.now
    for torrent in torrents where ActiveTransfers.isUploading(torrent) { lastUploads[torrent.id] = now }
    lastUploads = lastUploads.filter { now.timeIntervalSince($0.value) < Self.uploadHold }
    uploadExpiry?.cancel()
    uploadExpiry = nil
    if let next = lastUploads.values.min() {
      // The engine doesn't publish when nothing changes, so look again once the hold has passed.
      let delay = max(Self.uploadHold - now.timeIntervalSince(next), 0) + 0.1
      uploadExpiry = Task { [weak self] in
        try? await Task.sleep(for: .seconds(delay))
        guard !Task.isCancelled, let self, let update = self.lastUpdate else { return }
        self.refreshStatus(update)
      }
    }
    return ActiveTransfers(torrents, recentUploads: Set(lastUploads.keys), others: media.activeItems + web.activeItems)
  }

  /// Coalesces rapid preference changes (typing in a field) into one engine update.
  private func scheduleConfigurationPush() {
    configurationPush?.cancel()
    let session = store.session
    configurationPush = Task { [settings] in
      try? await Task.sleep(for: .milliseconds(400))
      guard !Task.isCancelled else { return }
      await session.updateConfiguration(settings.sessionConfiguration)
    }
  }

  /// Applies these preferences right away; when nothing is transferring, the next engine update
  /// could be a long time coming.
  private func observeStatusPreferences() {
    withObservationTracking {
      _ = settings.showDockProgress
      _ = settings.showLiveActivity
      _ = settings.widgetsIncludeCompleted
      _ = settings.alternativeSpeedsEnabled
    } onChange: { [weak self] in
      Task { @MainActor in
        guard let self, self.isRunning else { return }
        if let update = self.lastUpdate { self.refreshStatus(update) }
        self.observeStatusPreferences()
      }
    }
  }

  // MARK: Commands

  /// The Live Activity's buttons: this Mac's own transfers, video and audio and web downloads, also while the window shows a
  /// paired server's.
  func pauseEverything() { store.pauseAllHere() }

  func resumeEverything() { store.resumeAllHere() }

  private func execute(_ list: [SharedCommand]) {
    // These are this Mac's, also while the window shows a paired server: what's meant for a server goes there itself (ServerWidgets.swift).
    for command in list {
      switch command {
      case .pauseAll: store.pauseAllHere()
      case .resumeAll: store.resumeAllHere()
      case .setAlternativeSpeeds(let enabled): settings.alternativeSpeedsEnabled = enabled
      case .toggleAlternativeSpeeds: settings.alternativeSpeedsEnabled.toggle()
      // Videos and music from the web are in the widgets, too.
      case .pause(let id): if media.items.contains(where: { $0.id == id }) { media.pause(id) } else { store.pauseHere([TorrentID(rawValue: id)]) }
      case .resume(let id): if media.items.contains(where: { $0.id == id }) { media.resume(id) } else { store.resumeHere([TorrentID(rawValue: id)]) }
      case .addMagnet(let link):
        // From Shortcuts, where nobody may be there to answer a question.
        var options = AddTorrentOptions()
        options.save(to: settings.downloadLocation)
        store.addMagnet(link, options: options)
      case .open(let id): onOpen?(id)
      case .addFromClipboard: onPaste?()
      }
    }
  }

  /// Shows a finished transfer in the Finder. A cloud has no Finder: the background part opens the app for it.
  private func reveal(_ id: TorrentID) {
    if role == .background, store.isInCloud([id]) {
      onShow?(.transfer(id))
    } else {
      store.revealInFinder([id])
    }
  }
}
