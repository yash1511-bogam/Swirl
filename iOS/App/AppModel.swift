import MediaKit
import Observation
import SwiftUI
import TorrentEngine

/// Owns the engine and everything that lives as long as the app, like the Mac's `AppDelegate`.
@Observable
@MainActor
final class AppModel {
  static let shared = AppModel()

  let settings: AppSettings
  let phone = PhoneSettings()
  let store: TorrentStore
  let feeds: FeedStore
  let media: MediaStore
  let cloud: CloudStore
  let uploads: CloudUploads
  let navigator = Navigator()
  let conditions: Conditions
  let history = SpeedHistory()
  let updates = AppUpdates()
  @ObservationIgnored let notifier = Notifier()
  @ObservationIgnored let background = BackgroundTransfers()
  @ObservationIgnored let liveActivity = LiveActivityController()
  @ObservationIgnored let widgets = WidgetBridge()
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
    let library = AppFolder.library.appending(path: "Library.sqlite")
    AppContainer.repairLibrary(at: library)
    FolderAccess.restoreAccess()
    settings = AppSettings()
    let session = TorrentSession(configuration: settings.sessionConfiguration, databaseURL: library)
    store = TorrentStore(session: session, settings: settings)
    feeds = FeedStore(store: store, storageURL: AppFolder.library.appending(path: "Feeds.json"))
    cloud = CloudStore(url: AppFolder.library.appending(path: "Cloud.vault"))
    media = MediaStore(settings: settings, cloud: cloud, storageURL: AppFolder.library.appending(path: "Media.json"))
    uploads = CloudUploads(cloud: cloud, storageURL: AppFolder.library.appending(path: "Uploads.json"))
    conditions = Conditions(store: store, phone: phone)
    store.media = media
    store.cloud = cloud
    store.uploads = uploads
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
    background.onRefresh = { [weak self] in await self?.refreshInBackground() }
    background.onExpire = { [weak self] in self?.willBeSuspended() }
    notifier.configure()
    notifier.onAction = { [weak self] in self?.perform($1, on: $0) }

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
    store.start()
    feeds.start()
    media.start()
    uploads.start()
    conditions.start()
    commands = CommandObserver { [weak self] in self?.execute($0) }
    observePreferences()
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
    Inbox.empty(into: store, navigator)
    if AddFromClipboardIntent.take() { store.paste() }
    // Peers and trackers have given up on an app that was stopped for a while.
    if let left = lastLeft, Date.now.timeIntervalSince(left) > 60, !background.isRunning {
      store.reannounce(store.torrents.filter { $0.activity.isActive }.map(\.id))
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
    background.scheduleRefresh()
    media.persist()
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
    guard !background.isRunning, UIApplication.shared.applicationState == .background else { return }
    widgets.appWillPause()
  }

  /// iOS woke the app for a moment.
  private func refreshInBackground() async {
    start()
    await feeds.refreshAll()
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
    let active = activeTransfers(in: lastUpdate?.torrents ?? [])
    if active != self.active { self.active = active }
    // Until the engine has said what there is, widgets and the Live Activity keep what they had, rather than show that nothing's left.
    guard let update = lastUpdate else { return }
    if !active.isEmpty { wasPausedByPerson = false }
    liveActivity.update(active, uploadRate: update.statistics.uploadRate, isEnabled: settings.showLiveActivity, wasPaused: wasPausedByPerson)
    if active.isDownloading, phone.continuesInBackground { background.begin(active) }
    background.update(active.isDownloading ? active : ActiveTransfers([]))
    // What's gone isn't offered to be played or shared any more.
    let ids = Set(update.torrents.map(\.id.rawValue) + media.items.map(\.id))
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
    return ActiveTransfers(torrents, recentUploads: Set(lastUploads.keys), others: media.activeItems)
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
      let files = await store.details(for: id)?.files.filter { $0.priority != .skip } ?? []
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

  // MARK: Commands

  private func execute(_ list: [SharedCommand]) {
    for command in list {
      switch command {
      case .pauseAll: pauseAll()
      case .resumeAll: resumeAll()
      case .setAlternativeSpeeds(let isOn): settings.alternativeSpeedsEnabled = isOn
      case .toggleAlternativeSpeeds: settings.alternativeSpeedsEnabled.toggle()
      // Videos and music from the web are in the widgets, too.
      case .pause(let id): if media.items.contains(where: { $0.id == id }) { media.pause(id) } else { store.pause([TorrentID(rawValue: id)]) }
      case .resume(let id): if media.items.contains(where: { $0.id == id }) { media.resume(id) } else { store.resume([TorrentID(rawValue: id)]) }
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
      }
    }
  }

  func open(_ url: URL) {
    if url.scheme?.lowercased() == "swirl" {
      // swirl://transfer/<id>, swirl://add, swirl://media, or just swirl://open
      switch url.host() {
      case "transfer": navigator.show(TorrentID(rawValue: url.lastPathComponent))
      case "add": navigator.open(.transfers); navigator.isAdding = true
      case "paste": store.paste()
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
      guard let item = media.items.first(where: { $0.id == id }) else { return }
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
