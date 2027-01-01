import CloudStorage
import MediaKit
import Observation
import SwiftUI
import TorrentEngine

/// Owns the engine and everything that lives as long as the app, like the Mac's `AppDelegate`.
@Observable
@MainActor
final class AppModel {
  /// What a restore brought for the settings and the feeds goes in place first, before anything here reads them.
  static let shared: AppModel = {
    BackupStore.applyPending(in: AppFolder.library)
    return AppModel()
  }()

  let settings: AppSettings
  /// Covers the screens until the person shows it's them, when they turned that on.
  let lock: AppLock
  let phone = PhoneSettings()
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
  /// Folders that Swirl adds torrent files and magnet links from: looked into when it opens, while it's open, and at
  /// background refreshes, because iOS lets no app watch folders otherwise.
  let watched: WatchedFolderStore
  /// Which way traffic goes. Made before the session, so that nothing connects before the person's choice applies.
  let route: RouteStore
  let navigator = Navigator()
  let conditions: Conditions
  let history = SpeedHistory()
  let updates = AppUpdates()
  @ObservationIgnored let notifier = Notifier()
  @ObservationIgnored let background = BackgroundTransfers()
  /// iOS's own background transfers, which send uploads on while Swirl isn't running.
  @ObservationIgnored let systemUploads = BackgroundUploads(folder: AppFolder.library.appending(path: "Upload Parts", directoryHint: .isDirectory))
  /// iOS's own background downloads, which load web downloads on while Swirl isn't running.
  @ObservationIgnored let systemDownloads: BackgroundDownloads
  @ObservationIgnored let liveActivity = LiveActivityController()
  @ObservationIgnored let widgets = WidgetBridge()
  /// Widgets, controls, Shortcuts, the Live Activity and the Share sheet for paired servers, which only the app reaches (ServerWidgets.swift).
  @ObservationIgnored let serverWidgets = ServerWidgets(
    device: UIDevice.current.userInterfaceIdiom == .pad ? String(localized: "This iPad") : String(localized: "This iPhone"))
  /// Keeps the screen on while something moves or plays, if the person wants that.
  @ObservationIgnored let screen = ScreenAwake()
  /// Every transfer there is, to notice when one was removed.
  @ObservationIgnored private var known: Set<String> = []

  /// What's moving now, for the capsule above the tab bar.
  private(set) var active = ActiveTransfers([])
  /// Downloads that finished since the person last had the app open, for the greeting.
  private(set) var finishedWhileAway: [String] = []

  @ObservationIgnored private var commands: CommandObserver?
  @ObservationIgnored private var configurationPush: Task<Void, Never>?
  @ObservationIgnored private var lastUpdate: SessionUpdate?
  @ObservationIgnored private var lastUploads: [TorrentID: Date] = [:]
  @ObservationIgnored private var uploadExpiry: Task<Void, Never>?
  @ObservationIgnored private var unseen = 0
  @ObservationIgnored private var wasPausedByPerson = false
  @ObservationIgnored private var hasStarted = false
  private static let uploadHold: TimeInterval = 10

  private init() {
    DataAtRest.protect()
    let library = AppFolder.library.appending(path: "Library.sqlite")
    AppContainer.repairLibrary(at: library)
    FolderAccess.restoreAccess()
    settings = AppSettings()
    lock = AppLock(settings: settings)
    route = RouteStore(settings: settings, vaultURL: AppFolder.library.appending(path: "Proxy Passwords.vault"))
    let session = TorrentSession(configuration: settings.sessionConfiguration, databaseURL: library)
    session.countCloudMemory()
    store = TorrentStore(session: session, settings: settings)
    // Paired servers whose transfers the Transfers tab can show instead of this device's (RemoteServers.swift). The store keeps them.
    _ = RemoteServers(store: store, folder: AppFolder.library.appending(path: "Remote Servers", directoryHint: .isDirectory))
    feeds = FeedStore(store: store, storageURL: AppFolder.library.appending(path: "Feeds.json"))
    cloud = CloudStore(url: AppFolder.library.appending(path: "Cloud.vault"))
    media = MediaStore(settings: settings, cloud: cloud, storageURL: AppFolder.library.appending(path: "Media.json"))
    uploads = CloudUploads(cloud: cloud, storageURL: AppFolder.library.appending(path: "Uploads.json"))
    sync = CloudSync(cloud: cloud, storageURL: AppFolder.library.appending(path: "Sync.json"))
    web = WebDownloadStore(store: store, cloud: cloud, folder: AppFolder.library.appending(path: "Web Downloads", directoryHint: .isDirectory))
    systemDownloads = BackgroundDownloads(folder: AppFolder.library.appending(path: "Download Parts", directoryHint: .isDirectory), web: web)
    backups = BackupStore(store: store, feeds: feeds, library: AppFolder.library)
    watched = WatchedFolderStore(store: store, storageURL: AppFolder.library.appending(path: WatchMemory.fileName))
    conditions = Conditions(store: store, settings: settings)
    store.media = media
    store.web = web
    store.cloud = cloud
    store.uploads = uploads
    store.sync = sync
    // Before anything uploads, and before iOS tells what its background transfers did meanwhile.
    CloudHandOver.use(systemUploads, notes: AppFolder.library.appending(path: "Upload Parts.vault"))
    systemUploads.start()
    // The same for web downloads, whose parts iOS may have loaded meanwhile.
    web.system = systemDownloads
    systemDownloads.start()
  }

  func start() {
    guard !hasStarted else { return }
    hasStarted = true
    navigator.place = .tab(phone.firstTab)
    settings.onEngineSettingsChange = { [weak self] in self?.pushConfiguration() }
    store.onUpdate = { [weak self] in self?.handle($0) }
    store.onCompletion = { [weak self] id, name in self?.finished(id, name) }
    store.onFailure = { [weak self] id, name, message in
      guard let self, self.settings.notifyOnErrors else { return }
      self.notifier.failed(name, reason: message, subject: .torrent(id))
    }
    media.onChange = { [weak self] in self?.refreshStatus() }
    media.onCompletion = { [weak self] in self?.finished($0) }
    media.onFailure = { [weak self] item, message in
      guard let self, self.settings.notifyOnErrors else { return }
      self.notifier.failed(item.title, reason: message, subject: .media(item.id))
    }
    media.onRevealCloud = { [weak self] in self?.store.show($0) }
    uploads.onFinished = { [weak self] count, name in
      guard let self, self.settings.notifyOnCompletion else { return }
      self.notifier.uploaded(count, name: name, sound: self.settings.playCompletionSound)
    }
    web.onChange = { [weak self] in self?.refreshStatus() }
    web.onCompletion = { [weak self] in self?.finished($0) }
    connectWebDownloads()
    background.onRefresh = { [weak self] in await self?.refreshInBackground() }
    background.onExpire = { [weak self] in self?.willBeSuspended() }
    notifier.configure()
    notifier.onAction = { [weak self] in self?.perform($1, on: $0) }
    store.categories.onNotify = { [weak self] title, body, id in self?.notifier.afterwards(title, body: body, subject: .torrent(id)) }
    watched.onProblem = { [weak self] title, body in self?.notifier.afterwards(title, body: body, subject: .open) }
    // iOS opens Shortcuts only for an app that's in front. Otherwise it waits until Swirl is open again.
    store.categories.onAutomation = { request, name in
      guard let url = CategoryStore.shortcutURL(named: name, input: request.content?.path) else { return true }
      guard UIApplication.shared.applicationState == .active else { return false }
      UIApplication.shared.open(url)
      return true
    }

    #if DEBUG
    if Demo.isOn {
      Demo.prepare(self)
      return
    }
    if Demo.has("-mediaOnly") {
      // For trying real downloads from the web without the torrent engine, which opens a port.
      Demo.watchMainThread()
      media.start()
      return
    }
    #endif
    route.start()
    store.start()
    // What finishes or stops on a paired server tells here too, while Swirl runs (ServerMirror.swift).
    store.servers?.onServerEvent = { [weak self] link, event in
      guard let self, let notice = ServerNotice(event.topic, event.value, server: link.name) else { return }
      switch notice.kind {
      case .finished:
        if settings.notifyOnCompletion { notifier.finished(notice.name, subject: .open, file: nil, isPlayable: false, sound: settings.playCompletionSound) }
      case .failed:
        if settings.notifyOnErrors { notifier.failed(notice.name, reason: notice.reason, subject: .open) }
      case .uploaded(let count):
        // As for this device's own uploads.
        if settings.notifyOnCompletion { notifier.uploaded(title: UploadNotice.title(count: count), body: notice.name, sound: settings.playCompletionSound) }
      }
    }
    store.servers?.start()
    if let servers = store.servers {
      serverWidgets.onOpen = { [weak self] _, id in
        if let id { self?.navigator.show(TorrentID(rawValue: id)) } else { self?.navigator.open(.transfers) }
      }
      serverWidgets.onFollow = { [weak self] _ in self?.refreshActivity() }
      serverWidgets.start(servers)
    }
    feeds.start()
    media.start()
    web.start()
    uploads.start()
    // This device's folders wait for its own conditions, also while a paired server's transfers are shown.
    sync.mayStart = { [store] in store.deviceStatistics.waiting == nil }
    sync.start()
    backups.start()
    watched.start()
    conditions.connectionChanged = { [weak self] _ in self?.updateSystemUploads() }
    conditions.start()
    screen.start(store: store, settings: settings)
    commands = CommandObserver { [weak self] in self?.execute($0) }
    observePreferences()
    // iOS asks for memory back before it ends an app that keeps too much. The engine gives back what it can.
    NotificationCenter.default.addObserver(forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: .main) { [session = store.session] _ in
      Task { await session.memoryPressure(.warning) }
    }
  }

  // MARK: Coming and going

  private func lookForUpdates() {
    #if DEBUG
    if Demo.isOn { return Demo.pretendUpdate(self) }
    #endif
    updates.checkSometimes()
  }

  func becameActive() {
    settings.applyAppearance()
    lookForUpdates()
    unseen = 0
    notifier.setBadge(0)
    commands?.drain()
    serverWidgets.resume()
    Inbox.empty(into: store, navigator)
    if AddFromClipboardIntent.take() { store.paste() }
    store.categories.appBecameActive()
    web.appBecameActive()
    webDownloadsCameBack()
    watched.cameToFront()
    // What the system has left may be quite different now, and iOS only warns shortly before it ends an app.
    Task { [session = store.session] in await session.appCameToFront() }
    // Peers and trackers have given up on an app that was stopped for a while. Only on this device's transfers: a server that's
    // shown kept running.
    if let left = lastLeft, Date.now.timeIntervalSince(left) > 60, !background.isRunning {
      let ids = (lastUpdate?.torrents ?? []).filter { $0.activity.isActive }.map(\.id), session = store.session
      Task { await session.reannounce(ids) }
    }
    refreshStatus()
    // The scene says it's in front a moment before the app does, and only an app in front may start a Live
    // Activity. When nothing else changes, nobody would ask again.
    Task {
      try? await Task.sleep(for: .milliseconds(700))
      refreshStatus()
    }
  }

  func wentToBackground() {
    lastLeft = .now
    // iOS ends the connections to servers now: their widgets keep what they show, as of now.
    serverWidgets.pause()
    background.scheduleRefresh()
    media.persist()
    updateSystemUploads()
    web.persist()
    // What wasn't ready as Swirl left the screen, iOS starts when it suits it.
    lendWebDownloads()
    watched.wentAway()
    guard !background.isRunning else { return }
    background.finish { [weak self] in
      // The engine saves every few seconds while something changes. This leaves it the time to.
      try? await Task.sleep(for: .seconds(6))
      self?.willBeSuspended()
    }
  }

  private var lastLeft: Date? {
    get { UserDefaults.standard.object(forKey: "lastLeft") as? Date }
    set { UserDefaults.standard.set(newValue, forKey: "lastLeft") }
  }

  private func willBeSuspended() {
    // The parts of transfers that are ready go to iOS now, which sends them on while Swirl is suspended.
    updateSystemUploads()
    guard !background.isRunning, UIApplication.shared.applicationState == .background else { return }
    widgets.appWillPause()
  }

  /// What iOS's background transfers may take: a transfer's parts only while Swirl is about to be suspended, and mobile data
  /// only while the conditions allow it without a limit, because Swirl can't count what the system sends.
  private func updateSystemUploads() {
    let isLeaving = UIApplication.shared.applicationState == .background && !background.isRunning
    systemUploads.update(
      handsStreams: isLeaving, allowsMobileData: settings.queue.conditions.mobileData == .allowed, isOnMobileData: conditions.connection == .cellular)
  }

  /// iOS woke the app for a moment.
  private func refreshInBackground() async {
    start()
    // Only the feeds that are due: each has its own pace, and a server may have asked to be left alone.
    await feeds.refreshDue()
    await watched.refresh()
    try? await Task.sleep(for: .seconds(20))
    widgets.appWillPause()
  }

  // MARK: Updates

  private func handle(_ update: SessionUpdate) {
    // The engine decides when the speed schedule starts and ends; mirror that in the preference.
    let isScheduleActive = update.statistics.isScheduleActive
    if isScheduleActive != lastUpdate?.statistics.isScheduleActive ?? false, isScheduleActive || settings.scheduleEnabled {
      settings.scheduleChangedAlternativeSpeeds(to: isScheduleActive)
    }
    if lastUpdate == nil { noteWhatFinished(in: update.torrents) }
    lastUpdate = update
    conditions.check()
    history.add(download: store.downloadRate, upload: update.statistics.uploadRate)
    refreshStatus()
  }

  private func refreshStatus() {
    updateSystemUploads()
    systemDownloads.followRoute()
    let active = activeTransfers(in: lastUpdate?.torrents ?? [])
    if active != self.active { self.active = active }
    // Until the engine has said what there is, widgets and the Live Activity keep what they had, rather than show that nothing's left.
    guard let update = lastUpdate else { return }
    if !active.isEmpty { wasPausedByPerson = false }
    liveActivity.update(
      active, uploadRate: update.statistics.uploadRate, isEnabled: settings.showLiveActivity, wasPaused: wasPausedByPerson, following: serverWidgets.followed)
    if active.isDownloading, phone.continuesInBackground { background.begin(active) }
    background.update(active.isDownloading ? active : ActiveTransfers([]))
    // What's gone isn't offered to be played or shared any more.
    let ids = Set(update.torrents.map(\.id.rawValue) + media.items.map(\.id) + web.downloads.map(\.id))
    if ids != known {
      known = ids
      notifier.tidy(ids)
    }
    widgets.publish(update, media: media.items, active: active, alternativeSpeeds: settings.alternativeSpeedsEnabled, includeCompleted: settings.widgetsIncludeCompleted)
  }

  /// What's transferring now. Uploads come and go as peers ask for pieces, so one that just went quiet still
  /// counts for a few seconds.
  private func activeTransfers(in torrents: [TorrentSnapshot]) -> ActiveTransfers {
    let now = Date.now
    for torrent in torrents where ActiveTransfers.isUploading(torrent) { lastUploads[torrent.id] = now }
    lastUploads = lastUploads.filter { now.timeIntervalSince($0.value) < Self.uploadHold }
    uploadExpiry?.cancel()
    uploadExpiry = nil
    if let next = lastUploads.values.min() {
      let delay = max(Self.uploadHold - now.timeIntervalSince(next), 0) + 0.1
      uploadExpiry = Task { [weak self] in
        try? await Task.sleep(for: .seconds(delay))
        if !Task.isCancelled { self?.refreshStatus() }
      }
    }
    return ActiveTransfers(torrents, recentUploads: Set(lastUploads.keys), others: media.activeItems + web.activeItems)
  }

  /// The Live Activity alone, when the server that's shown sends something new.
  private func refreshActivity() {
    guard let update = lastUpdate else { return }
    liveActivity.update(
      active, uploadRate: update.statistics.uploadRate, isEnabled: settings.showLiveActivity, wasPaused: wasPausedByPerson, following: serverWidgets.followed)
  }

  func pauseAll() {
    wasPausedByPerson = true
    store.pauseAll()
  }

  func resumeAll() {
    wasPausedByPerson = false
    store.resumeAll()
  }

  /// Coalesces rapid preference changes, such as typing in a field, into one engine update.
  private func pushConfiguration() {
    configurationPush?.cancel()
    let session = store.session
    configurationPush = Task { [settings] in
      try? await Task.sleep(for: .milliseconds(400))
      if !Task.isCancelled { await session.updateConfiguration(settings.sessionConfiguration) }
    }
  }

  private func observePreferences() {
    withObservationTracking {
      _ = settings.showLiveActivity
      _ = settings.widgetsIncludeCompleted
      _ = settings.alternativeSpeedsEnabled
      _ = phone.continuesInBackground
    } onChange: { [weak self] in
      Task { @MainActor in
        guard let self else { return }
        if !self.phone.continuesInBackground { self.background.cancel() }
        self.refreshStatus()
        self.observePreferences()
      }
    }
  }

  // MARK: Finished

  private func noteWhatFinished(in torrents: [TorrentSnapshot]) {
    guard let left = lastLeft else { return }
    finishedWhileAway = torrents.filter { ($0.completedDate ?? .distantPast) > left }.map(\.name)
  }

  func forgetWhatFinished() { finishedWhileAway = [] }

  #if DEBUG
  func tick() { refreshStatus() }
  func pretendFinished(_ names: [String]) { finishedWhileAway = names }
  #endif

  private var isInFront: Bool { UIApplication.shared.applicationState == .active }

  private func countUnseen(_ name: String) {
    guard !isInFront else { return Haptics.play(.success) }
    finishedWhileAway.append(name)
    unseen += 1
    if phone.showsBadge { notifier.setBadge(unseen) }
  }

  private func finished(_ id: TorrentID, _ name: String) {
    countUnseen(name)
    guard settings.notifyOnCompletion else { return }
    Task {
      // One of this device's, also while a paired server is shown.
      let files = await store.session.details(for: id)?.files.filter { $0.priority != .skip } ?? []
      let main = files.max { $0.length < $1.length }
      let url: URL? = if let main { await store.session.fileURL(for: id, file: main.index) } else { nil }
      notifier.finished(name, subject: .torrent(id), file: url, isPlayable: main?.isPlayable == true, sound: settings.playCompletionSound)
    }
  }

  private func finished(_ item: MediaItem) {
    countUnseen(item.title)
    guard settings.notifyOnCompletion else { return }
    notifier.finished(item.title, subject: .media(item.id), file: item.fileURL, isPlayable: true, sound: settings.playCompletionSound)
  }

  /// Web downloads are told of the way video and audio are, and open there.
  private func finished(_ download: WebDownload) {
    countUnseen(download.name)
    guard settings.notifyOnCompletion else { return }
    notifier.finished(download.name, subject: .media(download.id), file: download.fileURL, isPlayable: false, sound: settings.playCompletionSound)
  }

  // MARK: Commands

  private func execute(_ list: [SharedCommand]) {
    // These are this device's, also while a paired server is shown: what's meant for a server goes there itself (ServerWidgets.swift).
    for command in list {
      switch command {
      case .pauseAll:
        wasPausedByPerson = true
        store.pauseAllHere()
      case .resumeAll:
        wasPausedByPerson = false
        store.resumeAllHere()
      case .setAlternativeSpeeds(let isOn): settings.alternativeSpeedsEnabled = isOn
      case .toggleAlternativeSpeeds: settings.alternativeSpeedsEnabled.toggle()
      // Videos and music from the web are in the widgets, too.
      case .pause(let id): if media.items.contains(where: { $0.id == id }) { media.pause(id) } else { store.pauseHere([TorrentID(rawValue: id)]) }
      case .resume(let id): if media.items.contains(where: { $0.id == id }) { media.resume(id) } else { store.resumeHere([TorrentID(rawValue: id)]) }
      case .addMagnet(let link):
        // From Shortcuts, where nobody may be there to answer a question.
        var options = AddTorrentOptions()
        options.save(to: settings.downloadLocation)
        store.addMagnet(link, options: options)
      case .open(let id):
        if let id { navigator.show(TorrentID(rawValue: id)) }
        if isInFront {
          Inbox.empty(into: store, navigator)
          if AddFromClipboardIntent.take() { store.paste() }
        }
      // The Mac's. Here the control leaves a note instead, for when Swirl is in front (PhoneIntents.swift).
      case .addFromClipboard: if isInFront { store.paste() }
      }
    }
  }

  func open(_ url: URL) {
    if url.scheme?.lowercased() == "swirl" {
      // A widget's link names the place it showed: this device, or a paired server.
      store.servers?.show(forLink: url)
      // swirl://transfer/<id>, swirl://add, swirl://media, or just swirl://open
      switch url.host() {
      case "transfer": navigator.show(TorrentID(rawValue: url.lastPathComponent))
      case "add": navigator.open(.transfers); navigator.isAdding = true
      // Any app or page can open this address, so the clipboard is only read once the person chooses Paste Link there.
      case "paste": navigator.open(.transfers); navigator.isAdding = true
      case "overview": navigator.showsOverview = true
      case let host?: if let tab = AppTab(rawValue: host) { navigator.open(tab) }
      case nil: break
      }
      return
    }
    store.open([url])
    if url.scheme?.lowercased() == "magnet" || url.isFileURL { navigator.open(.transfers) }
  }

  private func perform(_ action: Notifier.Action, on subject: Notifier.Subject) {
    // A transfer or download that tells is this device's own, so its page, player and files are too, also while a paired server
    // is shown.
    if subject != .open, store.remote != nil { store.servers?.show(nil) }
    switch subject {
    case .open: break
    case .torrent(let id):
      navigator.show(id, section: action == .open || action == .retry ? .general : .files)
      switch action {
      case .files: store.revealInFinder([id])
      case .retry: store.resume([id])
      case .play: play(id)
      case .share: Task { if let url = await contentURL(of: id) { ShareSheet.present([url]) } }
      case .open: break
      }
    case .media(let id):
      navigator.open(.media)
      guard let item = media.items.first(where: { $0.id == id }) else { return performOnWebDownload(action, id) }
      switch action {
      case .files: media.reveal(item)
      case .retry: media.resume(id)
      case .play: navigator.player = StreamRequest(media: item)
      case .share: if let url = item.fileURL { ShareSheet.present([url]) }
      case .open: break
      }
    }
  }

  func contentURL(of id: TorrentID) async -> URL? {
    guard let url = await store.details(for: id)?.contentURL, FileManager.default.fileExists(atPath: url.path) else { return nil }
    return url
  }

  /// Plays the largest video or song.
  func play(_ id: TorrentID) {
    Task {
      guard let file = await store.details(for: id)?.files.filter({ $0.isPlayable && $0.priority != .skip }).max(by: { $0.length < $1.length }) else { return }
      play(file, of: id)
    }
  }

  func play(_ file: FileSnapshot, of id: TorrentID) {
    navigator.player = StreamRequest(torrentID: id.rawValue, fileIndex: file.index, name: file.name, isAudio: MediaKinds.isMusic(file.name))
  }
}

/// The last few minutes of speed, for the overview's chart.
@Observable
@MainActor
final class SpeedHistory {
  struct Sample: Identifiable, Equatable {
    let id: Int
    var download: Double
    var upload: Double
  }
  private(set) var samples: [Sample] = []
  @ObservationIgnored private var next = 0

  func add(download: Double, upload: Double) {
    samples.append(Sample(id: next, download: download, upload: upload))
    next += 1
    if samples.count > 150 { samples.removeFirst(samples.count - 150) }
  }
}

/// The system's share sheet, for places outside a view.
@MainActor
enum ShareSheet {
  static func present(_ items: [Any]) {
    let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first { $0.activationState == .foregroundActive }
    guard var top = scene?.keyWindow?.rootViewController else { return }
    while let next = top.presentedViewController { top = next }
    let sheet = UIActivityViewController(activityItems: items, applicationActivities: nil)
    sheet.popoverPresentationController?.sourceView = top.view
    sheet.popoverPresentationController?.sourceRect = CGRect(x: top.view.bounds.midX, y: top.view.bounds.maxY - 80, width: 1, height: 1)
    top.present(sheet, animated: true)
  }
}
