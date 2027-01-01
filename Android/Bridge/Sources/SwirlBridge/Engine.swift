import CloudStorage
import Foundation
import MediaKit
import Network
import Observation
import OSLog
import TorrentEngine

/// Everything that runs on Android: the same models as the Mac app's, wired together the same way.
@MainActor
final class Engine {
  private(set) static var current: Engine?

  let settings: AppSettings
  let store: TorrentStore
  let feeds: FeedStore
  let media: MediaStore
  /// Ordinary downloads from the web: see Engine+Web.swift.
  let web: WebDownloadStore
  let cloud: CloudStore
  let uploads: CloudUploads
  /// Folders kept in step with cloud folders: see Engine+CloudManage.swift.
  let sync: CloudSync
  /// Which way traffic goes: see Engine+Route.swift.
  let route: RouteStore
  /// What really moves, for the `work` event.
  let work: WorkMonitor
  /// Backups, automatic copies, moving in from other apps and repairs: see Engine+Backup.swift.
  let backups: BackupStore
  /// Watched folders, which Kotlin lists and reads: see Engine+WatchedFolders.swift.
  let watched: WatchedFolderStore
  private(set) var isStopped = false
  /// Whether a host lent the stores (`init(hosting:)`), which it starts, hooks and stops itself.
  private(set) var isHosted = false
  private var configurationPush: Task<Void, Never>?
  private var isScheduleActive = false
  private var inspected: [String: Data] = [:]
  private var lookups: [UUID: Task<MediaInfo, any Error>] = [:]

  struct Options: Decodable {
    var dataDir: String
    var cacheDir: String
    var downloadDir: String
    var caBundle: String?
    var language: String?
    var timeZone: String?
    /// Where Android put the programs that came with the app.
    var libraryDir: String?
    var strings: [String: String]?
    /// "phone", "tablet" or "server", for how much memory transfers may use.
    var deviceClass: String?
    /// The connection check service's address from the build configuration, or nothing: see Engine+Reachability.swift.
    var connectionCheck: String?
  }

  // Only Android and Linux make the stores themselves. The Mac lends its own: see `host(_:)`.
  #if os(Android) || os(Linux)
  static func start(_ options: Options) {
    guard current == nil else { return }
    current = Engine(options)
  }
  #endif

  static func stop() async {
    guard let engine = current else { return }
    engine.isStopped = true
    engine.backups.stop()
    await engine.watched.stop()
    engine.feeds.shutdown()
    engine.media.shutdown()
    await engine.web.shutdown()
    engine.sync.stop()
    await engine.uploads.shutdown()
    await engine.store.session.shutdown()
    current = nil
  }

  #if os(Android) || os(Linux)
  private init(_ options: Options) {
    let data = URL(filePath: options.dataDir, directoryHint: .isDirectory)
    FolderAccess.defaultDownloadsFolder = URL(filePath: options.downloadDir, directoryHint: .isDirectory)
    MediaServiceClient.folders = (
      data.appending(path: "Media", directoryHint: .isDirectory),
      options.libraryDir.map { URL(filePath: $0, directoryHint: .isDirectory) } ?? data
    )
    AppSettings.deviceClass = options.deviceClass.flatMap(MemoryClass.init(rawValue:)) ?? .phone
    // What a restore brought for the settings and the feeds goes in place before anything reads them.
    BackupStore.applyPending(in: data)
    let settings = AppSettings()
    // Before the session, so that nothing connects before the person's choice applies.
    route = RouteStore(settings: settings, vaultURL: data.appending(path: "Proxy Passwords.vault"))
    let session = TorrentSession(configuration: settings.sessionConfiguration, databaseURL: data.appending(path: "Library.sqlite"))
    session.countCloudMemory()
    session.useConnectionCheckService(options.connectionCheck)
    self.settings = settings
    store = TorrentStore(session: session, settings: settings)
    feeds = FeedStore(store: store, storageURL: data.appending(path: "Feeds.json"))
    cloud = CloudStore(url: data.appending(path: "Cloud.vault"))
    media = MediaStore(settings: settings, cloud: cloud, storageURL: data.appending(path: "Media.json"))
    web = WebDownloadStore(store: store, cloud: cloud, folder: data.appending(path: "Web Downloads", directoryHint: .isDirectory), deviceAddresses: Engine.deviceAddresses)
    uploads = CloudUploads(cloud: cloud, storageURL: data.appending(path: "Uploads.json"))
    sync = CloudSync(cloud: cloud, storageURL: data.appending(path: "Sync.json"))
    work = WorkMonitor(store: store)
    backups = BackupStore(store: store, feeds: feeds, library: data)
    watched = WatchedFolderStore(store: store, storageURL: data.appending(path: WatchMemory.fileName))
    store.media = media
    store.web = web
    store.cloud = cloud
    store.uploads = uploads
    store.sync = sync

    settings.onEngineSettingsChange = { [weak self] in self?.pushConfiguration() }
    store.onUpdate = { [weak self] in self?.updated($0) }
    store.onCompletion = { id, name in Events.send("completed", ["id": id.rawValue, "name": name]) }
    store.onFailure = { id, name, message in Events.send("failed", ["id": id.rawValue, "name": name, "message": message]) }
    media.onCompletion = { item in Events.send("mediaCompleted", JSON.media(item)) }
    media.onFailure = { item, message in Events.send("mediaFailed", ["id": item.id, "name": item.title, "message": message]) }
    uploads.onFinished = { count, name in Events.send("uploadsFinished", ["count": count, "name": name] as JSON.Object) }

    route.start()
    store.start()
    feeds.start()
    media.start()
    // Picked files are copied to the cache first: see CloudBrowserPage.kt. Only those copies go, and only Android makes them.
    #if os(Android)
    let picked = URL(filePath: options.cacheDir, directoryHint: .isDirectory).deletingLastPathComponent().path + "/uploads/"
    uploads.onDone = { file in if file.path.hasPrefix(picked) { try? FileManager.default.removeItem(at: file) } }
    #endif
    uploads.start()
    startWeb()
    startSecureShell()
    // This device's own conditions, also while its window shows a paired server.
    sync.mayStart = { [store] in store.deviceWaitReason == nil }
    sync.start()
    work.start()
    backups.start()
    watched.onProblem = { title, body in Events.send("watch.notify", ["title": title, "body": body]) }
    watched.start()
    watch("settings") { [settings] in SettingsTable.all(settings) }
    watch("media", every: .milliseconds(400)) { [media] in ["items": media.items.map(JSON.media)] }
    watch("feeds") { [weak self] in self?.feedState ?? [:] }
    watch("feedRules") { [weak self] in self?.feedRulesState ?? [:] }
    watch("cloud") { [weak self] in self?.cloudState ?? [:] }
    watch("uploads", every: .milliseconds(400)) { [weak self] in self?.uploadState ?? [:] }
    watch("sync", every: .milliseconds(300)) { [weak self] in self?.syncState ?? [:] }
    watch("unfinished") { [weak self] in self?.unfinishedState ?? [:] }
    watch("work") { [weak self] in self?.workState ?? [:] }
    watch("route") { [weak self] in self?.routeState ?? [:] }
    watch("backups", every: .milliseconds(250)) { [weak self] in self?.backupState ?? [:] }
    watch("watchedFolders") { [weak self] in self?.watchedState ?? [:] }
    observeProblems()
    startCategories()
  }
  #endif

  /// The stores of a host that made, started and hooked them itself, such as the Mac's app and its background part
  /// (`SwirlHost`). The engine answers the same calls with them and sends the same events, and leaves the rest to the host:
  /// starting and stopping, the stores' hooks, and the problems it shows in its own window (Engine+Hosted.swift).
  private init(hosting stores: Stores) {
    settings = stores.settings
    store = stores.store
    feeds = stores.feeds
    media = stores.media
    web = stores.web
    cloud = stores.cloud
    uploads = stores.uploads
    sync = stores.sync
    route = stores.route
    work = WorkMonitor(store: stores.store)
    backups = stores.backups
    watched = stores.watched
    isHosted = true
    // What paired devices watch (RemoteTopics). `update` and the one-time events come from the host's hooks: `tell(_:)`.
    watch("settings") { [settings] in SettingsTable.all(settings) }
    watch("media", every: .milliseconds(400)) { [media] in ["items": media.items.map(JSON.media)] }
    watch("feeds") { [weak self] in self?.feedState ?? [:] }
    watch("feedRules") { [weak self] in self?.feedRulesState ?? [:] }
    watch("cloud") { [weak self] in self?.cloudState ?? [:] }
    watch("uploads", every: .milliseconds(400)) { [weak self] in self?.uploadState ?? [:] }
    // Also from afar: folders kept in step, unfinished uploads at the services, and categories, whose hooks stay the host's.
    watch("sync", every: .milliseconds(300)) { [weak self] in self?.syncState ?? [:] }
    watch("unfinished") { [weak self] in self?.unfinishedState ?? [:] }
    watchCategories()
    // And web downloads, whose hooks stay the host's too.
    watchWeb()
    // And the pages of the server's own: the route with its Test, the backups and what the watched folders did.
    watch("route") { [weak self] in self?.routeState ?? [:] }
    watch("backups", every: .milliseconds(250)) { [weak self] in self?.backupState ?? [:] }
    watch("watchedFolders") { [weak self] in self?.watchedState ?? [:] }
    observeHostedProblems()
  }

  /// Answers with a host's stores from now on, until `release()`.
  @discardableResult
  static func host(_ stores: Stores) -> Engine {
    if let current { return current }
    let engine = Engine(hosting: stores)
    current = engine
    return engine
  }

  /// Gives a host's stores back: nothing more is watched or sent, and the host keeps running them.
  static func release() {
    guard let engine = current, engine.isHosted else { return }
    engine.isStopped = true
    current = nil
  }

  /// Sends an event now, and again whenever something it was made of has changed.
  private func watch(_ name: String, every pause: Duration = .milliseconds(150), _ value: @escaping @MainActor () -> JSON.Object) {
    guard !isStopped else { return }
    let state = withObservationTracking(value) { [weak self] in
      Task { @MainActor [weak self] in
        // Changes often come in groups.
        try? await Task.sleep(for: pause)
        self?.watch(name, every: pause, value)
      }
    }
    Events.send(name, state)
  }

  /// The model shows problems and waiting torrent files in its window. Here they become events.
  private func observeProblems() {
    guard !isStopped else { return }
    withObservationTracking {
      _ = store.presentedError?.id
      _ = store.pendingTorrents.count
    } onChange: { [weak self] in Task { @MainActor [weak self] in self?.observeProblems() } }
    if let problem = store.presentedError {
      store.presentedError = nil
      Events.send("problem", ["title": problem.title, "message": problem.message])
    }
    // Only a feed's rule adds torrents by itself, and nobody is there to choose their options.
    for pending in store.pendingTorrents {
      store.pendingTorrents.removeAll { $0.id == pending.id }
      var options = AddTorrentOptions()
      options.save(to: settings.downloadLocation)
      store.add(data: pending.data, options: options)
    }
  }

  func updated(_ update: SessionUpdate) {
    // The engine decides when the speed schedule starts and ends; mirror that in the setting. A host does that itself.
    let isActive = update.statistics.isScheduleActive
    if !isHosted, isActive != isScheduleActive, isActive || settings.scheduleEnabled { settings.scheduleChangedAlternativeSpeeds(to: isActive) }
    isScheduleActive = isActive
    Events.send(
      "update",
      [
        "torrents": update.torrents.map(JSON.torrent), "statistics": JSON.statistics(update.statistics),
        "labels": store.labels.map { ["name": $0.name, "count": $0.count] as JSON.Object },
        "trackers": store.trackers.map { ["host": $0.host, "count": $0.count] as JSON.Object },
      ] as JSON.Object)
  }

  /// Coalesces rapid changes, such as dragging a slider, into one update.
  private func pushConfiguration() {
    configurationPush?.cancel()
    configurationPush = Task { [settings, session = store.session] in
      try? await Task.sleep(for: .milliseconds(400))
      guard !Task.isCancelled else { return }
      await session.updateConfiguration(settings.sessionConfiguration)
    }
  }

  private var feedState: JSON.Object {
    var state: JSON.Object = ["feeds": JSON.encode(feeds.feeds), "isRefreshing": feeds.isRefreshing, "downloadsAutomatically": feeds.rules.downloadsAutomatically]
    state["items"] = Dictionary(uniqueKeysWithValues: feeds.items.map { ($0.key.uuidString, JSON.encode($0.value)) })
    if let error = feeds.lastError { state["lastError"] = error }
    return state
  }

  /// Before the person asks something of the feeds: the same error as the last time is a new one then, for whoever reads the state.
  /// A host shows it in its own window, which forgets it when it's closed there.
  private func forgetFeedError() {
    if !isHosted, feeds.lastError != nil { feeds.lastError = nil }
  }

  private var cloudState: JSON.Object {
    var state: JSON.Object = ["accounts": cloud.accounts.map(JSON.account)]
    if let problem = cloud.vaultProblem { state["problem"] = problem.localizedDescription }
    return state
  }

  private var uploadState: JSON.Object {
    [
      "items": uploads.items.map {
        JSON.object([
          "id": $0.id.uuidString, "name": CloudPath.name($0.location.path), "location": JSON.encode($0.location), "size": $0.size, "sent": $0.sent,
          "problem": $0.problem, "problemKind": $0.problem == nil ? nil : $0.problemKind?.rawValue, "nextTry": $0.nextTry?.timeIntervalSince1970,
        ])
      }, "finished": uploads.finished, "done": finishedUploads, "held": uploads.isHeld,
    ]
  }

  // MARK: Calls

  func call(_ method: String, _ a: Arguments) async throws -> Any? {
    let session = store.session
    switch method {
    case "app.samples":
      #if DEBUG
      store.showSamples()
      media.showSamples()
      web.showSamples()
      feeds.showSamples()
      #endif
    #if os(Android) || os(Linux)
    case "app.network": reportNetwork(a)
    #endif
    case let name where Engine.isRouteMethod(name): return try await routeCall(name, a)
    case "app.memoryPressure", "app.memoryUsage", "app.cameToFront": return try await memoryCall(method, a)
    case let name where name.hasPrefix("diagnostics."): return try await diagnosticsCall(name, a)
    case let name where name.hasPrefix("web."): return try await webCall(name, a)
    case "portMapping.retry": return try await portMappingCall(method, a)
    case let name where name.hasPrefix("cloudSeeding."): return try await cloudSeedingCall(name, a)
    case "reachability.check": return try await reachabilityCall(method, a)
    case let name where name.hasPrefix("trackers."): return try await trackersCall(name, a)
    case let name where name.hasPrefix("ssh."): return try await secureShellCall(name, a)
    case let name where name.hasPrefix("pairingCode."): return try pairingCall(name, a)
    case let name where Engine.isWebSeedMethod(name): return try await webSeedCall(name, a)
    case let name where Engine.isBlocklistMethod(name): return try await blocklistCall(name, a)
    case "check.pause", "check.resume": return try await checkCall(method, a)
    case let name where ["conditions.", "history.", "mobileData.", "queue."].contains(where: { name.hasPrefix($0) }): return try await queueCall(name, a)
    case "settings.get": return SettingsTable.all(settings)
    case "settings.set": try SettingsTable.set(a.values, in: settings)

    case "torrent.inspect": return try inspect(a)
    case "torrent.space": return try space(a)
    case "torrent.file": return try await torrentFileCall(a)
    case "torrent.add":
      let token = try a.text("token")
      guard let data = inspected[token] else { throw BridgeError.missing("token") }
      let id = try await session.add(torrentFile: data, options: try options(a), keepingToTheInternet: a.flag(Self.internetOnly))
      inspected[token] = nil
      return ["id": id.rawValue]
    case "torrent.addMagnet":
      let added = try options(a)
      let id = try await session.add(magnet: try a.text("uri"), options: added, keepingToTheInternet: a.flag(Self.internetOnly))
      // Says how much temporary space its pieces need once its metadata is there (TorrentStore+TemporarySpace.swift).
      store.noteLinkForSpace(id, options: added)
      return ["id": id.rawValue]
    case "torrent.resume": await session.resume(try a.torrents())
    case "torrent.pause": await session.pause(try a.torrents())
    case "torrent.stop": await session.stop(try a.torrents())
    case "torrent.forceStart": await session.forceStart(try a.torrents())
    case "torrent.recheck": await session.recheck(try a.torrents())
    case "torrent.reannounce": await session.reannounce(try a.torrents())
    case "torrent.remove":
      // What can't be deleted from the cloud is reported as a problem, and stays in the list.
      if a.flag("deleteFiles") { await store.removeWithFiles(try a.torrents()) } else { await session.remove(try a.torrents(), deleteData: a.flag("deleteData")) }
    case "torrent.resumeAll": store.resumeAll()
    case "torrent.pauseAll": store.pauseAll()
    case "torrent.setLabels": for id in try a.torrents() { await session.setLabels(id, a.texts("labels")) }
    case "torrent.setPriority":
      guard let priority = a.integer("priority").flatMap(TransferPriority.init(rawValue:)) else { throw BridgeError.missing("priority") }
      await session.setPriority(try a.torrents(), priority)
    case "torrent.setSequential": await session.setSequential(try a.torrents(), a.flag("on"))
    case "torrent.setSuperSeeding": await session.setSuperSeeding(try a.torrents(), a.flag("on"))
    case "torrent.setLimits": await session.setLimits(try a.torrent(), download: a.integer("download"), upload: a.integer("upload"))
    case "torrent.setSeedingGoals":
      await session.setSeedingGoals(try a.torrent(), ratio: a.number("ratio")?.doubleValue, minutes: a.integer("minutes"))
    case "torrent.setFilePriorities": await session.setFilePriorities(try a.torrent(), a.priorities("priorities"))
    case "torrent.rename": try await session.rename(try a.torrent(), to: try a.text("name"))
    case "torrent.renameFile":
      guard let index = a.integer("index") else { throw BridgeError.missing("index") }
      try await session.renameFile(try a.torrent(), index: index, to: try a.text("name"))
    // One batch for all of them, noted in the library, that goes on after the app was closed (TorrentSession+Moving.swift).
    case "torrent.move": return ["batch": await store.move(try a.torrents(), to: URL(filePath: try a.text("folder"), directoryHint: .isDirectory))]
    case "torrent.moveInQueue": await session.moveInQueue(try a.torrents(), to: a.integer("to") ?? 0)
    case "torrent.addTracker": try await session.addTracker(try a.torrent(), url: try a.text("url"), keepingToTheInternet: a.flag(Self.internetOnly))
    case "torrent.removeTracker": await session.removeTracker(try a.torrent(), url: try a.text("url"))
    case "torrent.addPeer":
      guard let port = a.integer("port").flatMap(UInt16.init(exactly:)) else { throw BridgeError.missing("port") }
      try await session.addPeer(try a.torrent(), address: PeerAddress(host: try a.text("host"), port: port), keepingToTheInternet: a.flag(Self.internetOnly))
    case "torrent.details":
      guard let details = await store.details(for: try a.torrent()) else { throw SessionError.notFound }
      return JSON.details(details)
    case "torrent.streamURL":
      guard let index = a.integer("index"), let url = await session.streamURL(for: try a.torrent(), file: index) else { throw SessionError.notFound }
      return ["url": url.absoluteString]
    case "torrent.create": return try await create(a)

    case "feed.add":
      guard let url = URL(string: try a.text("url").trimmingCharacters(in: .whitespacesAndNewlines)), url.scheme != nil else { throw URLError(.badURL) }
      forgetFeedError()
      await feeds.addFeed(url: url, filter: a.optionalText("filter") ?? "")
    case "feed.remove": feeds.remove(try a.uuid())
    case "feed.refresh":
      let id = try a.uuid()
      forgetFeedError()
      await feeds.refresh(id)
    case "feed.refreshAll":
      forgetFeedError()
      await feeds.refreshAll()
    case let name where Engine.isFeedRuleMethod(name): return try await feedRulesCall(name, a)
    case "feed.setFilter": feeds.updateFilter(try a.uuid(), filter: try a.text("filter"))
    case "feed.markRead": feeds.mark(try feedItem(a), read: a.flag("read", true))
    case "feed.markAllRead": feeds.markAllRead(try? a.uuid())
    case "feed.download": return try await download(try feedItem(a), to: try a.place())

    case "cloud.accounts":
      await cloud.load()
      return cloud.accounts.map(JSON.account)
    case "cloud.connect": return try await connect(a)
    case "cloud.remove": try await store.removeConnection(try a.uuid())
    case "cloud.list":
      let path = try a.text("path"), drive = try drive(a)
      let items = JSON.encode(try await drive.list(path))
      // In an encrypted connection, those its passwords don't decrypt aren't among them.
      return ["items": items, "hidden": (drive as? CryptDrive)?.hiddenCount(in: path) ?? 0] as [String: Any]
    case "cloud.createFolder": try await drive(a).createFolder(try a.text("path"))
    case "cloud.delete":
      let path = try a.text("path"), drive = try drive(a)
      guard let item = try await drive.list(CloudPath.parent(path)).first(where: { $0.path == path }) else { throw CloudError.notFound(CloudPath.name(path)) }
      try await drive.delete(item)
    case "cloud.playURL":
      let path = try a.text("path"), drive = try drive(a)
      guard let item = try await drive.list(CloudPath.parent(path)).first(where: { $0.path == path }) else { throw CloudError.notFound(CloudPath.name(path)) }
      return address(try await cloud.playback.address(for: item, on: drive))
    case "cloud.stopPlaying": if let url = URL(string: try a.text("url")) { await cloud.playback.stop(url) }
    case "cloud.upload":
      uploads.add(a.texts("files").map { URL(filePath: $0) }, to: CloudLocation(account: try a.uuid(), path: a.optionalText("path") ?? ""))
    case "cloud.retryUpload": uploads.retry(try a.uuid())
    case "cloud.cancelUpload": uploads.remove(try a.uuid())
    case let name where Engine.isCloudManageMethod(name): return try await cloudManageCall(name, a)
    case let name where name.hasPrefix("uploads."): return try await uploadsCall(name, a)
    case let name where name.hasPrefix("unfinished."): return try await unfinishedCall(name, a)
    case let name where name.hasPrefix("category."): return try await categoryCall(name, a)
    case let name where name.hasPrefix("backup.") || name.hasPrefix("import."): return try await backupCall(name, a)
    case let name where Engine.isWatchMethod(name): return try await watchCall(name, a)

    case "media.info":
      // From a device afar that doesn't manage this one, only a page on the internet (Engine+FromAfar.swift).
      let link = try a.text("url"), id = UUID(), isFromAfar = a.flag(Self.internetOnly)
      if isFromAfar { try await Self.checkFromAfar(media: link) }
      let task = Task { [media] in try await media.info(for: link, keepingToTheInternet: isFromAfar) }
      lookups[id] = task
      defer { lookups[id] = nil }
      return JSON.encode(try await task.value)
    case "media.cancelLookups": for task in lookups.values { task.cancel() }
    case "media.share":
      // A copy that the app made for this.
      let link = try media.shared.take(URL(filePath: try a.text("path")), moving: true)
      return ["link": link, "path": media.shared.file(for: link)?.path]
    case "media.unshare": media.forget(try a.text("url"))
    case "media.add":
      // From a device afar that doesn't manage this one, only what's on the internet (Engine+FromAfar.swift).
      let link = try a.text("url"), isFromAfar = a.flag(Self.internetOnly)
      var info = try JSON.decode(MediaInfo.self, a.values["info"])
      if isFromAfar { info = try await Self.fromAfar(link, info) }
      media.add(
        link, info: info, options: try JSON.decode(MediaOptions.self, a.values["options"]), location: try a.place() ?? settings.downloadLocation,
        keepingToTheInternet: isFromAfar)
    case "media.pause": media.pause(try a.text("id"))
    case "media.resume", "media.retry":
      // Notifications of web downloads offer to try again the way those of video and audio do.
      let id = try a.text("id")
      if web.download(id) != nil { web.resume(id) } else { media.resume(id) }
    case "media.remove":
      if a.flag("deleteFile") { try await media.removeWithFile(try a.text("id")) } else { media.remove(try a.text("id")) }
    case "media.removeFinished": media.removeFinished()
    case "media.playURL": return try await mediaPlayCall(a)
    default: throw BridgeError.unknownMethod(method)
    }
    return nil
  }

  private func options(_ a: Arguments) throws -> AddTorrentOptions {
    var options = AddTorrentOptions()
    options.save(to: try a.place() ?? settings.downloadLocation)
    options.startPaused = a.flag("paused")
    options.sequential = a.flag("sequential")
    options.labels = a.texts("labels")
    // More cloud folders that get the files too, as "account/path".
    options.alsoSendTo = a.texts("alsoSendTo")
    options.priority = a.integer("priority").flatMap(TransferPriority.init(rawValue:)) ?? .normal
    options.filePriorities = a.priorities("filePriorities")
    options.skipHashCheck = a.flag("skipHashCheck")
    options.category = a.categoryChoice()
    options.source = a.source()
    options.placeIsChosen = a.flag("placeIsChosen")
    // Files that may be at the cloud folder already are checked there first.
    options.usesFilesThere = a.flag("usesFilesThere")
    return options
  }

  private func inspect(_ a: Arguments) throws -> JSON.Object {
    let data: Data
    // No more than any torrent file has: a path can come from another device, and a large file would fill the memory.
    let limit = LimitedLoader.torrentLimit
    if let text = a.optionalText("base64") {
      guard text.utf8.count <= (limit / 3 + 1) * 4 else { throw LimitedLoader.Problem.tooLarge }
      guard let decoded = Data(base64Encoded: text) else { throw BridgeError.missing("base64") }
      data = decoded
    } else {
      data = try Self.contents(of: try a.text("path"), limit: limit)
    }
    let metainfo = try Metainfo(data: data), info = metainfo.info
    let token = UUID().uuidString
    // Ones that were looked at and never added don't pile up.
    if inspected.count >= 8 { inspected.removeAll() }
    inspected[token] = data
    // What its pieces need on this device if it goes to the cloud. The app says so when the person chooses that.
    let space = store.session.temporarySpace(for: info)
    return JSON.object([
      "token": token, "name": info.name, "totalSize": info.totalSize, "isPrivate": info.isPrivate, "comment": metainfo.comment,
      "files": info.contentFiles.map { ["index": $0.index, "path": $0.path, "length": $0.length] as JSON.Object },
      "trackers": metainfo.trackerTiers.map { $0.map(TrackerURL.withoutLogin) },
      "infoHash": info.infoHashes.id.rawValue, "version": info.version.rawValue,
      "temporarySpace": space.map(Self.json),
    ])
  }

  /// A small file by its path, such as a torrent file: only a plain file, and no more than `limit` bytes of it, also if it
  /// grows while it's read.
  static func contents(of path: String, limit: Int) throws -> Data {
    let url = URL(filePath: path).resolvingSymlinksInPath()
    let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
    guard attributes[.type] as? FileAttributeType == .typeRegular else { throw BridgeError.missing("path") }
    if let size = attributes[.size] as? NSNumber, size.int64Value > Int64(limit) { throw LimitedLoader.Problem.tooLarge }
    let file = try FileHandle(forReadingFrom: url)
    defer { try? file.close() }
    let data = try file.read(upToCount: limit + 1) ?? Data()
    guard data.count <= limit else { throw LimitedLoader.Problem.tooLarge }
    return data
  }

  /// What a torrent that was looked at needs on this device on its way to the cloud, for the files that are chosen, as on
  /// the Mac and the iPhone. The app asks again whenever the choice changes.
  private func space(_ a: Arguments) throws -> JSON.Object {
    guard let data = inspected[try a.text("token")] else { throw BridgeError.missing("token") }
    let info = try Metainfo(data: data).info
    let skipped = Set(a.list("skipped").compactMap { ($0 as? NSNumber)?.intValue })
    let space = store.session.temporarySpace(for: info, files: Set(info.contentFiles.map(\.index)).subtracting(skipped))
    return JSON.object(["temporarySpace": space.map(Self.json)])
  }

  private static func json(_ space: TemporarySpace) -> JSON.Object {
    JSON.object(["needed": space.needed, "available": space.available, "missing": space.missing, "note": space.note, "problem": space.problem])
  }

  private func create(_ a: Arguments) async throws -> JSON.Object {
    var options = TorrentCreator.Options()
    options.format = a.optionalText("format").flatMap(TorrentCreator.Format.init(rawValue:)) ?? .hybrid
    options.pieceLength = a.integer("pieceLength").flatMap { $0 > 0 ? $0 : nil }
    options.comment = a.optionalText("comment")
    options.isPrivate = a.flag("isPrivate")
    options.webSeeds = a.texts("webSeeds")
    options.trackerTiers = a.list("trackers").compactMap { ($0 as? [Any])?.compactMap { $0 as? String } ?? ($0 as? String).map { [$0] } }.filter { !$0.isEmpty }
    let source = URL(filePath: try a.text("path")), output = URL(filePath: try a.text("output")), final = options
    try await Task.detached(priority: .userInitiated) {
      let relay = Locked(-1)
      let data = try TorrentCreator().create(from: source, options: final) { value in
        let percent = Int(value * 100)
        let isNew = relay.withLock { last in
          defer { last = percent }
          return last != percent
        }
        if isNew { Events.send("creating", ["path": source.path, "progress": value] as JSON.Object) }
      }
      try data.write(to: output, options: .atomic)
    }.value
    return ["path": output.path]
  }

  private func feedItem(_ a: Arguments) throws -> FeedItem {
    let feed = try a.uuid("feedID"), id = try a.text("itemID")
    guard let item = feeds.items[feed]?.first(where: { $0.id == id }) else { throw BridgeError.missing("itemID") }
    return item
  }

  /// Adds what a feed links to. A web page or a film isn't a torrent, so then the answer is where to look for its video.
  private func download(_ item: FeedItem, to place: SaveLocation?) async throws -> JSON.Object {
    guard let target = item.torrentURL ?? item.link?.absoluteString else { throw URLError(.badURL) }
    var options = AddTorrentOptions()
    options.save(to: place ?? settings.downloadLocation)
    var id: TorrentID?
    if target.lowercased().hasPrefix("magnet:") {
      id = try await store.session.add(magnet: target, options: options)
    } else {
      guard let url = URL(string: target), ["http", "https"].contains(url.scheme?.lowercased()) else { throw URLError(.badURL) }
      do { id = try await store.session.add(torrentFile: try await feeds.torrentFile(for: item), options: options) } catch is TorrentStore.IsMedia { return ["media": target] }
    }
    feeds.downloadedByHand(item, as: id)
    return JSON.object(["id": id?.rawValue])
  }

  private func drive(_ a: Arguments) throws -> any CloudDrive {
    guard let drive = cloud.drive(try a.uuid()) else { throw CloudError.connectionRemoved }
    return drive
  }

  private func connect(_ a: Arguments) async throws -> JSON.Object {
    await cloud.load()
    // A service Swirl no longer works with can't be connected again: its saved connection can only be removed.
    guard let provider = CloudProvider(rawValue: try a.text("provider")), provider != .retired else { throw BridgeError.missing("provider") }
    let existing = cloud.account(try? a.uuid())
    // A new one keeps the ID the device chose, so that it finds it again in the state, also after a lost answer.
    var account = existing ?? CloudAccount(id: (try? a.uuid()) ?? UUID(), provider: provider, name: "")
    account.name = try a.text("name")
    for (name, value) in a.values["values"] as? JSON.Object ?? [:] {
      guard let field = CloudField(rawValue: name), let value = value as? String else { continue }
      // Credentials are never shown again, so an empty one means it stays the same.
      if existing != nil, field.isCredential, value.isEmpty { continue }
      account[field] = value
    }
    // Encrypting its files before they're uploaded: see Engine+Crypt.swift.
    try applyEncryption(a, to: &account, saved: existing)
    // Its key on this device, certificate, authorities and server in between: see Engine+SecureShell.swift.
    try applySecureShell(a, to: &account, saved: existing)
    // Another server has another key.
    if existing?[.host] != account[.host] || existing?[.port] != account[.port] { account.hostKey = nil }
    // The person said that it's the right server, or wants to see the new key of one that changed.
    let trusted = a.optionalText("trusts")
    if trusted != nil { account.hostKey = nil }
    let canDelete = try await cloud.connect(account, trusting: trusted)
    if existing != nil { store.connectionChanged(account.id) }
    var result = JSON.account(cloud.account(account.id) ?? account)
    result["canDelete"] = canDelete
    return result
  }

  func address(_ url: URL) -> JSON.Object {
    let isPlaylist = url.pathExtension.lowercased() == "m3u8"
    return JSON.object(["url": url.isFileURL ? url.path : url.absoluteString, "type": isPlaylist ? "application/vnd.apple.mpegurl" : nil])
  }
}
