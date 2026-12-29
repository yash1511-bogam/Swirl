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
  let cloud: CloudStore
  let uploads: CloudUploads
  private var isStopped = false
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
  }

  static func start(_ options: Options) {
    guard current == nil else { return }
    current = Engine(options)
  }

  static func stop() async {
    guard let engine = current else { return }
    engine.isStopped = true
    engine.media.shutdown()
    await engine.store.session.shutdown()
    current = nil
  }

  private init(_ options: Options) {
    let data = URL(filePath: options.dataDir, directoryHint: .isDirectory)
    FolderAccess.defaultDownloadsFolder = URL(filePath: options.downloadDir, directoryHint: .isDirectory)
    MediaServiceClient.folders = (
      data.appending(path: "Media", directoryHint: .isDirectory),
      options.libraryDir.map { URL(filePath: $0, directoryHint: .isDirectory) } ?? data
    )
    let settings = AppSettings()
    let session = TorrentSession(configuration: settings.sessionConfiguration, databaseURL: data.appending(path: "Library.sqlite"))
    self.settings = settings
    store = TorrentStore(session: session, settings: settings)
    feeds = FeedStore(store: store, storageURL: data.appending(path: "Feeds.json"))
    cloud = CloudStore(url: data.appending(path: "Cloud.vault"))
    media = MediaStore(settings: settings, cloud: cloud, storageURL: data.appending(path: "Media.json"))
    uploads = CloudUploads(cloud: cloud)
    store.media = media
    store.cloud = cloud
    store.uploads = uploads

    settings.onEngineSettingsChange = { [weak self] in self?.pushConfiguration() }
    store.onUpdate = { [weak self] in self?.updated($0) }
    store.onCompletion = { id, name in Events.send("completed", ["id": id.rawValue, "name": name]) }
    store.onFailure = { id, name, message in Events.send("failed", ["id": id.rawValue, "name": name, "message": message]) }
    media.onCompletion = { item in Events.send("mediaCompleted", JSON.media(item)) }
    media.onFailure = { item, message in Events.send("mediaFailed", ["id": item.id, "name": item.title, "message": message]) }

    store.start()
    feeds.start()
    media.start()
    watch("settings") { [settings] in SettingsTable.all(settings) }
    watch("media", every: .milliseconds(400)) { [media] in ["items": media.items.map(JSON.media)] }
    watch("feeds") { [weak self] in self?.feedState ?? [:] }
    watch("cloud") { [weak self] in self?.cloudState ?? [:] }
    watch("uploads", every: .milliseconds(400)) { [weak self] in self?.uploadState ?? [:] }
    observeProblems()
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

  private func updated(_ update: SessionUpdate) {
    // The engine decides when the speed schedule starts and ends; mirror that in the setting.
    let isActive = update.statistics.isScheduleActive
    if isActive != isScheduleActive, isActive || settings.scheduleEnabled { settings.scheduleChangedAlternativeSpeeds(to: isActive) }
    isScheduleActive = isActive
    Events.send(
      "update",
      [
        "torrents": update.torrents.map(JSON.torrent), "statistics": JSON.statistics(update.statistics),
        "labels": store.labels.map { ["name": $0.name, "count": $0.count] }, "trackers": store.trackers.map { ["host": $0.host, "count": $0.count] },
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
    var state: JSON.Object = ["feeds": JSON.encode(feeds.feeds), "isRefreshing": feeds.isRefreshing]
    state["items"] = Dictionary(uniqueKeysWithValues: feeds.items.map { ($0.key.uuidString, JSON.encode($0.value)) })
    if let error = feeds.lastError { state["lastError"] = error }
    return state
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
          "problem": $0.problem,
        ])
      }, "finished": uploads.finished,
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
      feeds.showSamples()
      #endif
    case "app.network": NWPathMonitor.report(isAvailable: a.flag("available", true))
    case "settings.get": return SettingsTable.all(settings)
    case "settings.set": try SettingsTable.set(a.values, in: settings)

    case "torrent.inspect": return try inspect(a)
    case "torrent.add":
      let token = try a.text("token")
      guard let data = inspected[token] else { throw BridgeError.missing("token") }
      let id = try await session.add(torrentFile: data, options: try options(a))
      inspected[token] = nil
      return ["id": id.rawValue]
    case "torrent.addMagnet": return ["id": try await session.add(magnet: try a.text("uri"), options: try options(a)).rawValue]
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
    case "torrent.setLimits": await session.setLimits(try a.torrent(), download: a.integer("download"), upload: a.integer("upload"))
    case "torrent.setSeedingGoals":
      await session.setSeedingGoals(try a.torrent(), ratio: a.number("ratio")?.doubleValue, minutes: a.integer("minutes"))
    case "torrent.setFilePriorities": await session.setFilePriorities(try a.torrent(), a.priorities("priorities"))
    case "torrent.rename": try await session.rename(try a.torrent(), to: try a.text("name"))
    case "torrent.renameFile":
      guard let index = a.integer("index") else { throw BridgeError.missing("index") }
      try await session.renameFile(try a.torrent(), index: index, to: try a.text("name"))
    case "torrent.move": try await session.move(try a.torrent(), to: URL(filePath: try a.text("folder"), directoryHint: .isDirectory))
    case "torrent.moveInQueue": await session.moveInQueue(try a.torrents(), to: a.integer("to") ?? 0)
    case "torrent.addTracker": await session.addTracker(try a.torrent(), url: try a.text("url"))
    case "torrent.removeTracker": await session.removeTracker(try a.torrent(), url: try a.text("url"))
    case "torrent.addPeer":
      guard let port = a.integer("port").flatMap(UInt16.init(exactly:)) else { throw BridgeError.missing("port") }
      await session.addPeer(try a.torrent(), address: PeerAddress(host: try a.text("host"), port: port))
    case "torrent.details":
      guard let details = await store.details(for: try a.torrent()) else { throw SessionError.notFound }
      return JSON.details(details)
    case "torrent.streamURL":
      guard let index = a.integer("index"), let url = await session.streamURL(for: try a.torrent(), file: index) else { throw SessionError.notFound }
      return ["url": url.absoluteString]
    case "torrent.create": return try await create(a)

    case "feed.add":
      guard let url = URL(string: try a.text("url").trimmingCharacters(in: .whitespacesAndNewlines)), url.scheme != nil else { throw URLError(.badURL) }
      await feeds.addFeed(url: url, filter: a.optionalText("filter") ?? "")
    case "feed.remove": feeds.remove(try a.uuid())
    case "feed.refresh", "feed.refreshAll": await feeds.refreshAll()
    case "feed.setFilter": feeds.updateFilter(try a.uuid(), filter: try a.text("filter"))
    case "feed.markRead": feeds.mark(try feedItem(a), read: a.flag("read", true))
    case "feed.markAllRead": feeds.markAllRead(try? a.uuid())
    case "feed.download": return try await download(try feedItem(a), to: try a.place())

    case "cloud.accounts":
      await cloud.load()
      return cloud.accounts.map(JSON.account)
    case "cloud.connect": return try await connect(a)
    case "cloud.trust":
      guard var account = cloud.account(try a.uuid()) else { throw CloudError.connectionRemoved }
      account.hostKey = a.optionalText("hostKey").flatMap { $0.isEmpty ? nil : $0 }
      _ = try await cloud.connect(account)
      store.connectionChanged(account.id)
    case "cloud.remove": try await store.removeConnection(try a.uuid())
    case "cloud.list": return ["items": JSON.encode(try await drive(a).list(try a.text("path")))]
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

    case "media.info":
      let link = try a.text("url"), id = UUID()
      let task = Task { [media] in try await media.info(for: link) }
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
      media.add(
        try a.text("url"), info: try JSON.decode(MediaInfo.self, a.values["info"]), options: try JSON.decode(MediaOptions.self, a.values["options"]),
        location: try a.place() ?? settings.downloadLocation)
    case "media.pause": media.pause(try a.text("id"))
    case "media.resume", "media.retry": media.resume(try a.text("id"))
    case "media.remove":
      if a.flag("deleteFile") { try await media.removeWithFile(try a.text("id")) } else { media.remove(try a.text("id")) }
    case "media.removeFinished": media.removeFinished()
    case "media.playURL": return address(try await media.stream(for: try a.text("id")))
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
    options.priority = a.integer("priority").flatMap(TransferPriority.init(rawValue:)) ?? .normal
    options.filePriorities = a.priorities("filePriorities")
    options.skipHashCheck = a.flag("skipHashCheck")
    return options
  }

  private func inspect(_ a: Arguments) throws -> JSON.Object {
    let data: Data
    if let text = a.optionalText("base64") {
      guard let decoded = Data(base64Encoded: text) else { throw BridgeError.missing("base64") }
      data = decoded
    } else {
      data = try Data(contentsOf: URL(filePath: try a.text("path")))
    }
    let metainfo = try Metainfo(data: data), info = metainfo.info
    let token = UUID().uuidString
    // Ones that were looked at and never added don't pile up.
    if inspected.count >= 8 { inspected.removeAll() }
    inspected[token] = data
    return JSON.object([
      "token": token, "name": info.name, "totalSize": info.totalSize, "isPrivate": info.isPrivate, "comment": metainfo.comment,
      "files": info.contentFiles.map { ["index": $0.index, "path": $0.path, "length": $0.length] as JSON.Object }, "trackers": metainfo.trackerTiers,
      "infoHash": info.infoHashes.id.rawValue, "version": info.version.rawValue,
    ])
  }

  private func create(_ a: Arguments) async throws -> JSON.Object {
    var options = TorrentCreator.Options()
    options.format = a.optionalText("format").flatMap(TorrentCreator.Format.init(rawValue:)) ?? .hybrid
    options.pieceLength = a.integer("pieceLength").flatMap { $0 > 0 ? $0 : nil }
    options.comment = a.optionalText("comment")
    options.isPrivate = a.flag("isPrivate")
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
        if isNew { Events.send("creating", ["path": source.path, "progress": value]) }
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
      guard let url = URL(string: target) else { throw URLError(.badURL) }
      let (bytes, response) = try await URLSession.shared.bytes(from: url)
      if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) { throw URLError(.badServerResponse) }
      let type = response.mimeType?.lowercased() ?? ""
      if type == "text/html" || type.hasPrefix("video/") || type.hasPrefix("audio/") {
        bytes.task.cancel()
        return ["media": target]
      }
      var data = Data()
      for try await byte in bytes { data.append(byte) }
      id = try await store.session.add(torrentFile: data, options: options)
    }
    feeds.mark(item, read: true, downloaded: true)
    return JSON.object(["id": id?.rawValue])
  }

  private func drive(_ a: Arguments) throws -> any CloudDrive {
    guard let drive = cloud.drive(try a.uuid()) else { throw CloudError.connectionRemoved }
    return drive
  }

  private func connect(_ a: Arguments) async throws -> JSON.Object {
    await cloud.load()
    guard let provider = CloudProvider(rawValue: try a.text("provider")) else { throw BridgeError.missing("provider") }
    let existing = cloud.account(try? a.uuid())
    var account = existing ?? CloudAccount(provider: provider, name: "")
    account.name = try a.text("name")
    for (name, value) in a.values["values"] as? JSON.Object ?? [:] {
      guard let field = CloudField(rawValue: name), let value = value as? String else { continue }
      // Credentials are never shown again, so an empty one means it stays the same.
      if existing != nil, field.isCredential, value.isEmpty { continue }
      account[field] = value
    }
    // Another server has another key.
    if existing?[.host] != account[.host] || existing?[.port] != account[.port] { account.hostKey = nil }
    let canDelete = try await cloud.connect(account)
    if existing != nil { store.connectionChanged(account.id) }
    var result = JSON.account(cloud.account(account.id) ?? account)
    result["canDelete"] = canDelete
    return result
  }

  private func address(_ url: URL) -> JSON.Object {
    let isPlaylist = url.pathExtension.lowercased() == "m3u8"
    return JSON.object(["url": url.isFileURL ? url.path : url.absoluteString, "type": isPlaylist ? "application/vnd.apple.mpegurl" : nil])
  }
}
