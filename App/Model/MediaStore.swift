#if canImport(AppKit)
import AppKit
#else
import UIKit
#endif
import CloudStorage
import Foundation
import MediaKit
import Observation
import TorrentEngine

/// A video or audio download from the web.
struct MediaItem: Codable, Identifiable, Equatable {
  enum State: String, Codable { case waiting, downloading, converting, paused, finished, failed }

  var id = UUID().uuidString
  var url: String
  var title: String
  var author: String?
  var duration: Double?
  var thumbnail: String?
  var options: MediaOptions
  var isCompatible: Bool
  var folder: String
  var state: State = .waiting
  var fraction: Double?
  var receivedBytes: Int64 = 0
  var totalBytes: Int64?
  var file: String?
  /// Set when it goes straight to the cloud. Once it's finished, `path` is the file's own.
  var cloud: CloudLocation?
  var error: MediaError?
  var added = Date.now
  var lookup: String?
  /// A paired device that doesn't manage this one added it from afar: the tools only reach the internet for it, and it plays
  /// only from a web address (`MediaJob.keepsToTheInternet`). Nil for no.
  var keepsToTheInternet: Bool?

  // Only meaningful for a while, so these aren't saved.
  /// Where it can be played before it's downloaded.
  var stream: String?
  /// Whether what has arrived can be played from here. Nil until enough of it is there to find out.
  var isPartPlayable: Bool?
  var bytesPerSecond: Double = 0
  var eta: Double?

  private enum CodingKeys: String, CodingKey {
    case id, url, title, author, duration, thumbnail, options, isCompatible, folder, state, fraction, receivedBytes, totalBytes, file, cloud, error
    case added, keepsToTheInternet
  }

  var isActive: Bool { state == .waiting || state == .downloading || state == .converting }
  var isRunning: Bool { state == .downloading || state == .converting }
  var fileURL: URL? { file.map { URL(filePath: $0) } }

  /// Whether it can be played now. It arrives from its start to its end, so a tenth of it is enough to begin with.
  var canPlay: Bool {
    switch state {
    case .finished: true
    case .failed: false
    default: SharedMedia.isShared(url) || isPartPlayable == true || (fraction ?? 0) >= Self.enough && (stream != nil || lookup == nil)
    }
  }
  static let enough = 0.1
}

/// Videos and audio downloaded from web pages with yt-dlp and FFmpeg.
@Observable
@MainActor
final class MediaStore {
  /// More at once rarely finishes sooner, and sites may slow down or block busy connections.
  private static let maximumRunning = 3
  /// How long the helper stays around after the last request.
  private static let idleDelay: Duration = .seconds(15)
  /// How often a download is tried again after losing its connection, which takes about half an hour. One that goes to the
  /// cloud keeps trying for as long as uploads do (`retryDelay`).
  private static let patience = 9

  private(set) var items: [MediaItem] = []
  /// The last options chosen, which the next download starts with.
  var options: MediaOptions { didSet { saveOptions() } }

  @ObservationIgnored var onChange: (() -> Void)?
  @ObservationIgnored var onCompletion: ((MediaItem) -> Void)?
  @ObservationIgnored var onFailure: ((MediaItem, String) -> Void)?
  @ObservationIgnored var onRevealCloud: ((CloudLocation) -> Void)?
  @ObservationIgnored private let settings: AppSettings
  @ObservationIgnored private let cloud: CloudStore
  /// Names that uploads in progress will take, so two at once don't choose the same.
  @ObservationIgnored private var reservedNames: [String: CloudLocation] = [:]
  /// Where those that go straight to the cloud got to there, to go on from after an interruption (MediaStore+Cloud.swift).
  @ObservationIgnored let cloudNotes: MediaCloudNotes
  @ObservationIgnored private let storageURL: URL
  @ObservationIgnored private let client = MediaServiceClient()
  @ObservationIgnored private var tasks: [String: Task<Void, Never>] = [:]
  @ObservationIgnored private var lookups = 0
  @ObservationIgnored private var idle: Task<Void, Never>?
  /// Downloads that lost their connection, how often, and when they're tried again.
  @ObservationIgnored private var interrupted: [String: (count: Int, until: Date)] = [:]
  /// Whether folders of removed downloads were looked for.
  @ObservationIgnored private var hasTidied = false
  @ObservationIgnored private var isShowingSamples = false
  /// Files that other apps handed over.
  @ObservationIgnored let shared: SharedMedia
  /// The paired server whose video and audio this copy shows, or nil for this device's own (ServerMirror.swift).
  @ObservationIgnored weak var server: ServerMirror?

  init(settings: AppSettings, cloud: CloudStore, storageURL: URL) {
    self.settings = settings
    self.cloud = cloud
    self.storageURL = storageURL
    shared = SharedMedia(folder: storageURL.deletingLastPathComponent().appending(path: "Shared", directoryHint: .isDirectory))
    cloudNotes = MediaCloudNotes(url: storageURL.deletingLastPathComponent().appending(path: "Media Uploads.json"))
    options =
      UserDefaults.standard.data(forKey: "mediaOptions").flatMap { try? JSONDecoder().decode(MediaOptions.self, from: $0) }
      ?? MediaOptions()
    client.onEvent = { [weak self] in self?.handle($0) }
  }

  func start() {
    defer { shared.discardAll(except: items.map(\.url)) }
    guard let saved = SavedList.load([MediaItem].self, from: storageURL) else { return }
    // Anything that was running when the app quit carries on.
    items = saved.map { item in
      var item = item
      if item.isRunning || item.state == .failed && item.error == .network {
        item.state = .waiting
        item.error = nil
      }
      #if !os(macOS)
      item.folder = AppContainer.current(item.folder)
      item.file = item.file.map(AppContainer.current)
      #endif
      return item
    }
    Task {
      await cloud.load()
      // What arrived of downloads that aren't on the list anymore is removed at their services.
      cloudNotes.keepOnly(Set(items.map(\.id))) { [cloud] in cloud.drive($0) }
      startNext()
    }
  }

  // MARK: Adding

  /// - Parameter keepingToTheInternet: A paired device that doesn't manage this one asked from afar: the tools only reach the
  ///   internet for it, and a file from another app is no link.
  func info(for link: String, keepingToTheInternet: Bool = false) async throws -> MediaInfo {
    if let server { return try await server.mediaInfo(link) }
    if SharedMedia.isShared(link), !keepingToTheInternet { return try await info(ofShared: link) }
    return try await lookUp(link, keepingToTheInternet: keepingToTheInternet)
  }

  /// What's in a file from another app. The system knows more about most of them, and the tools know more kinds.
  private func info(ofShared link: String) async throws -> MediaInfo {
    guard let file = shared.file(for: link) else { throw MediaError.unavailable }
    #if canImport(AVFoundation)
    if let info = await MediaFile.info(of: file) { return info }
    #endif
    guard SharedMedia.beginsLikeMedia(file) else { throw MediaError.notMedia }
    let source = try await serve(file)
    defer { stopServing(source) }
    do {
      var info = try await lookUp(source.absoluteString)
      info.title = file.deletingPathExtension().lastPathComponent
      info.thumbnail = file.absoluteString
      // The address was only for looking at it.
      info.lookup = nil
      info.videoStream = nil
      info.audioStream = nil
      return info
    } catch MediaError.unsupportedSite, MediaError.unavailable {
      throw MediaError.notMedia
    }
  }

  /// Lets go of a file from another app that nothing was chosen for.
  func forget(_ link: String) { if !items.contains(where: { $0.url == link }) { shared.discard(link) } }

  private func serve(_ file: URL) async throws -> URL {
    let local = try LocalFile(file)
    return try await cloud.playback.address(for: local.item, on: local, isForPlayer: false, type: SharedMedia.type(of: file.lastPathComponent))
  }

  private func stopServing(_ address: URL) { Task { await cloud.playback.stop(address) } }

  private func lookUp(_ link: String, keepingToTheInternet: Bool = false) async throws -> MediaInfo {
    lookups += 1
    idle?.cancel()
    defer {
      lookups -= 1
      scheduleDisconnect()
    }
    return try await withTaskCancellationHandler {
      try await client.info(for: link, keepingToTheInternet: keepingToTheInternet)
    } onCancel: {
      Task { @MainActor in self.client.cancelLookups() }
    }
  }

  /// Adds one download, or one for each video in a playlist.
  /// - Parameter keepingToTheInternet: From a paired device that doesn't manage this one (`MediaItem.keepsToTheInternet`).
  func add(_ link: String, info: MediaInfo, options: MediaOptions, location: SaveLocation, keepingToTheInternet: Bool = false) {
    if let server {
      self.options = options
      return server.addMedia(link, info: info, options: options, location: location)
    }
    self.options = options
    let folder = if case .folder(let url) = location { url } else { settings.downloadFolder }
    let new: [MediaItem]
    if info.entries.isEmpty {
      new = [
        MediaItem(
          url: link, title: info.title.isEmpty ? link : info.title, author: info.author, duration: info.duration, thumbnail: info.thumbnail,
          options: options, isCompatible: info.isCompatible(maxHeight: options.maxHeight), folder: folder.path, lookup: info.lookup,
          stream: options.kind == .audio ? info.audioStream : info.videoStream)
      ]
    } else {
      // Details of each video aren't known yet. Most sites have H.264 up to 1080p.
      new = info.entries.map {
        MediaItem(
          url: $0.url, title: $0.title ?? $0.url, author: info.title, thumbnail: $0.thumbnail, options: options,
          isCompatible: (options.maxHeight ?? .max) <= 1080, folder: folder.path)
      }
    }
    items.insert(
      contentsOf: new.map {
        var item = $0
        item.cloud = location.cloud
        if keepingToTheInternet { item.keepsToTheInternet = true }
        return item
      }, at: 0)
    changed()
    startNext()
  }

  // MARK: Actions

  var canPauseAny: Bool { items.contains(where: \.isActive) }
  var canResumeAny: Bool { items.contains { $0.state == .paused || $0.state == .failed } }

  func pause(_ id: String) {
    if let server { return server.mediaCall("media.pause", id) }
    guard let index = index(of: id), items[index].isActive else { return }
    items[index].state = .paused
    settle(index)
    client.cancel(id)
    changed()
    startNext()
  }

  func resume(_ id: String) {
    if let server { return server.mediaCall("media.resume", id) }
    guard let index = index(of: id), items[index].state == .paused || items[index].state == .failed else { return }
    items[index].state = .waiting
    items[index].error = nil
    interrupted[id] = nil
    changed()
    startNext()
  }

  func pauseAll() { for item in items where item.isActive { pause(item.id) } }
  func resumeAll() { for item in items where item.state == .paused || item.state == .failed { resume(item.id) } }

  /// Takes a download off the list. Finished files stay where they are.
  func remove(_ id: String) {
    if let server { return server.removeMedia(id) }
    guard let index = index(of: id) else { return }
    let item = items.remove(at: index)
    if item.isActive { client.cancel(id) }
    shared.discard(item.url)
    if item.state != .finished, !isShowingSamples {
      let running = tasks[id]
      Task {
        await running?.value
        client.discard(id)
        // What arrived of it at the service would stay there, and be charged for, without being seen.
        cloudNotes.discard(id) { [cloud] in cloud.drive($0) }
        cloudNotes.remove(id)
        scheduleDisconnect()
      }
    }
    changed()
    startNext()
  }

  /// Removes a finished download along with its file in the cloud.
  func removeWithFile(_ id: String) async throws {
    if let server { return try await server.removeMediaWithFile(id) }
    if let item = items.first(where: { $0.id == id }), item.state == .finished, let location = item.cloud {
      await cloud.load()
      guard let drive = cloud.drive(location.account) else { throw CloudError.connectionRemoved }
      do { try await drive.delete(CloudItem(path: location.path, isFolder: false, size: item.totalBytes)) } catch CloudError.notFound {}
      cloud.changes += 1
    }
    remove(id)
  }

  func removeFinished() {
    if let server { return server.removeFinishedMedia() }
    items.removeAll { $0.state == .finished }
    changed()
  }

  /// Stops what was on its way to a connection that's gone.
  func connectionRemoved(_ account: UUID) {
    for item in items where item.cloud?.account == account && item.isActive {
      guard let index = index(of: item.id) else { continue }
      items[index].state = .failed
      items[index].error = .other(CloudError.connectionRemoved.localizedDescription)
      settle(index)
      client.cancel(item.id)
    }
    changed()
    startNext()
  }

  /// Downloads that are still being saved to a connection.
  func unfinished(in account: UUID) -> [MediaItem] { items.filter { $0.cloud?.account == account && $0.state != .finished } }

  func reveal(_ item: MediaItem) {
    if let server { return server.notHere(.filesThere) }
    if let location = item.cloud {
      onRevealCloud?(item.state == .finished ? CloudLocation(account: location.account, path: CloudPath.parent(location.path)) : location)
      return
    }
    guard let url = item.fileURL else { return }
    #if os(macOS)
    if FileManager.default.fileExists(atPath: url.path) {
      NSWorkspace.shared.activateFileViewerSelecting([url])
    } else {
      NSWorkspace.shared.open(url.deletingLastPathComponent())
    }
    #else
    FilesApp.show(FileManager.default.fileExists(atPath: url.path) ? url : url.deletingLastPathComponent())
    #endif
  }

  func reveal(id: String) { if let item = items.first(where: { $0.id == id }) { reveal(item) } }

  #if os(macOS)
  /// Opens a finished file in its default app, or in another.
  func open(_ item: MediaItem, with app: URL? = nil) {
    if let server { return server.notHere(.filesThere) }
    if item.cloud != nil { return reveal(item) }
    guard let url = item.fileURL else { return }
    guard FileManager.default.fileExists(atPath: url.path) else { return reveal(item) }
    if let app {
      NSWorkspace.shared.open([url], withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration())
    } else {
      NSWorkspace.shared.open(url)
    }
  }
  #endif

  /// Where a download can be played from the site while it's still arriving. Looks the link up again
  /// when the address isn't known, such as after reopening the app.
  func stream(for id: String) async throws -> URL {
    if let server { return try await server.mediaStream(id) }
    guard let item = items.first(where: { $0.id == id }) else { throw MediaError.unavailable }
    if let url = item.fileURL ?? shared.file(for: item.url) { return url }
    if item.state == .finished, let location = item.cloud {
      guard let drive = cloud.drive(location.account) else { throw MediaError.other(CloudError.connectionRemoved.localizedDescription) }
      return try await cloud.playback.address(
        for: CloudItem(path: location.path, isFolder: false, size: item.totalBytes), on: drive)
    }
    if let stream = item.stream, let url = URL(string: stream), item.keepsToTheInternet != true || Self.isWebAddress(stream) { return url }
    // What has arrived already, and the rest as it comes.
    if let size = item.totalBytes, let part = await client.partial(id) {
      let growing = GrowingFile(part.file, named: part.name, size: size)
      return try await cloud.playback.address(for: growing.item, on: growing, isForPlayer: false, type: SharedMedia.type(of: part.name))
    }
    let info = try await info(for: item.url, keepingToTheInternet: item.keepsToTheInternet == true)
    var stream = item.options.kind == .audio ? info.audioStream : info.videoStream
    // One added from afar plays from the web, never from a file or an address on this device, which streams read here.
    if item.keepsToTheInternet == true, let found = stream, !Self.isWebAddress(found) { stream = nil }
    if let index = index(of: id) { items[index].stream = stream }
    guard let stream, let url = URL(string: stream) else { throw MediaError.notStreamable }
    return url
  }

  /// A web address that isn't this device by its name or number.
  static func isWebAddress(_ text: String) -> Bool {
    guard let url = URL(string: text), let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
      var host = url.host(percentEncoded: false)?.lowercased(), !host.isEmpty
    else { return false }
    if host.hasPrefix("["), host.hasSuffix("]") { host = String(host.dropFirst().dropLast()) }
    return !(host == "localhost" || host.hasSuffix(".localhost") || host.hasPrefix("127.") || host == "::1" || host == "0.0.0.0" || host == "::")
  }

  /// Called once nobody plays from an address any more. A server's copy lets go of its stream there too (ServerMirror.swift).
  func stopStream(_ address: URL) {
    guard address.host() == "127.0.0.1" else { return }
    if let server { server.stopPlaying(address) } else { stopServing(address) }
  }

  /// Forgets an address the site no longer accepts.
  func forgetStream(for id: String) { if let index = index(of: id) { items[index].stream = nil } }

  #if os(macOS)
  // MARK: Other formats

  /// What's in a file that the app serves on this Mac.
  func look(at address: URL) async throws -> MediaShape {
    lookups += 1
    idle?.cancel()
    defer {
      lookups -= 1
      scheduleDisconnect()
    }
    return try await client.look(at: address)
  }

  /// Plays it for macOS's player, and keeps the helper open until `stopPlaying`.
  func play(_ address: URL, _ shape: MediaShape, _ plan: PlaybackPlan) -> LivePlayback {
    lookups += 1
    idle?.cancel()
    return LivePlayback(address, shape, plan) { [client] job in
      try await client.play(job)
    } close: { [client] id in
      Task { @MainActor in client.stopPlaying(id) }
    }
  }

  func stopPlaying(_ playback: LivePlayback) async {
    await playback.stop()
    lookups -= 1
    scheduleDisconnect()
  }

  /// Converts it for a paired device (App/Integration/Remote/MacConverter.swift), and keeps the helper open until
  /// `stopConverting`, which every conversion that started gets once.
  func convert(_ job: PlaybackJob) async throws -> FileHandle {
    lookups += 1
    idle?.cancel()
    do {
      return try await client.play(job)
    } catch {
      lookups -= 1
      scheduleDisconnect()
      throw error
    }
  }

  func stopConverting(_ id: String) {
    client.stopPlaying(id)
    lookups -= 1
    scheduleDisconnect()
  }
  #endif

  // MARK: Combined progress

  var downloadRate: Double { items.reduce(0) { $0 + ($1.isRunning ? $1.bytesPerSecond : 0) } }

  /// Running downloads, for the Dock icon and Live Activity.
  var activeItems: [ActiveTransfers.Item] {
    items.filter(\.isRunning).map {
      .init(
        id: $0.id, name: $0.title, direction: .download, progress: $0.state == .converting ? 1 : $0.fraction, rate: $0.bytesPerSecond,
        goal: Double($0.totalBytes ?? 0))
    }
  }

  // MARK: Running

  private func index(of id: String) -> Int? { items.firstIndex { $0.id == id } }

  /// What the paired server has, in the copy that shows it (ServerMirror.swift). This device's own store never gets it.
  func show(server items: [MediaItem]) { self.items = items }

  private func startNext() {
    guard !isShowingSamples else { return }
    // Oldest first: new items go to the top of the list.
    while items.count(where: \.isRunning) < Self.maximumRunning,
      let index = items.lastIndex(where: { $0.state == .waiting && tasks[$0.id] == nil && (interrupted[$0.id]?.until ?? .distantPast) <= .now })
    {
      if !hasTidied {
        hasTidied = true
        client.keepOnly(items.map(\.id))
      }
      items[index].state = .downloading
      let item = items[index]
      idle?.cancel()
      tasks[item.id] = Task { [weak self] in
        await self?.run(item)
        self?.finished(item.id)
      }
    }
    changed()
    scheduleDisconnect()
  }

  private func finished(_ id: String) {
    tasks[id] = nil
    startNext()
  }

  private var speedLimit: Int? {
    let limit =
      settings.alternativeSpeedsEnabled ? settings.alternativeDownloadLimit : (settings.downloadLimitEnabled ? settings.downloadLimit : 0)
    // A limit set from afar may be too large to multiply.
    return limit > 0 ? min(limit, Int.max / 1024) * 1024 : nil
  }

  private func run(_ item: MediaItem) async {
    var job = MediaJob(
      id: item.id, url: item.url, options: item.options, isCompatible: item.isCompatible, bytesPerSecond: speedLimit, lookup: item.lookup)
    job.keepsToTheInternet = item.keepsToTheInternet
    if SharedMedia.isShared(item.url) {
      do {
        guard let file = shared.file(for: item.url) else { throw MediaError.unavailable }
        let source = try await serve(file)
        defer { stopServing(source) }
        job.url = source.absoluteString
        // It's on this device already.
        job.bytesPerSecond = nil
        await run(item, job)
        if items.first(where: { $0.id == item.id })?.state == .finished { shared.discard(item.url) }
      } catch {
        failed(item, error)
        changed()
      }
      return
    }
    await run(item, job)
  }

  private func run(_ item: MediaItem, _ job: MediaJob) async {
    if item.cloud != nil { return await runToCloud(item, job) }
    do {
      let result = try await client.download(job)
      let saved = try await MediaFileSaver.save(result.file, named: result.name, in: URL(filePath: item.folder))
      client.discard(item.id)
      guard let index = index(of: item.id) else { return }
      items[index].state = .finished
      items[index].fraction = 1
      items[index].file = saved.path
      if let size = (try? saved.resourceValues(forKeys: [.fileSizeKey]))?.fileSize { items[index].totalBytes = Int64(size) }
      settle(index)
      onCompletion?(items[index])
    } catch {
      failed(item, error)
    }
    changed()
  }

  private func failed(_ item: MediaItem, _ error: any Error) {
    let reason = (error as? MediaError) ?? .other(error.localizedDescription)
    // Paused or removed, rather than failed.
    guard let index = index(of: item.id), items[index].isRunning else { return }
    let count = (interrupted[item.id]?.count ?? 0) + 1
    if reason.isTemporary || (error as? CloudError)?.isTemporary == true, let delay = retryDelay(item, attempt: count) {
      // It goes on by itself, from where it got to. People on the move lose their connection all the time.
      interrupted[item.id] = (count, .now.addingTimeInterval(delay))
      items[index].state = .waiting
      settle(index)
      Task { [weak self] in
        try? await Task.sleep(for: .seconds(delay + 1))
        self?.startNext()
      }
      return
    }
    interrupted[item.id] = nil
    if item.cloud != nil { cloudNotes.gaveUp(item.id) }
    items[index].state = .failed
    items[index].error = reason
    settle(index)
    onFailure?(items[index], reason.message)
  }

  /// How long until it's tried again by itself: one on its way to the cloud for as long as uploads are (`CloudRetry`), and
  /// others for about half an hour. Nil once that's over.
  private func retryDelay(_ item: MediaItem, attempt: Int) -> Double? {
    if item.cloud != nil { return cloudNotes.retryDelay(for: item.id, attempt: attempt) }
    return attempt <= Self.patience ? Double(min(10 << (attempt - 1), 300)) : nil
  }

  /// Passes a download on to the cloud while it arrives, without saving any of it here, within the limit for uploads to the
  /// cloud. After an interruption it's made again from its start, and its upload goes on where the service got to, where the
  /// service can do that: what's there already is compared, not sent again (MediaStore+Cloud.swift).
  private func runToCloud(_ item: MediaItem, _ job: MediaJob) async {
    guard let location = item.cloud else { return }
    var writer: ReplayingWriter?
    var target: (place: CloudLocation, name: String, size: Int64?)?
    var resumed = cloudNotes.upload(of: item.id)
    do {
      guard let drive = cloud.drive(location.account) else { throw CloudError.connectionRemoved }
      // Finds out about problems with the storage before anything is downloaded.
      let taken: [String]
      do { taken = CloudPath.taken(try await drive.list(location.path)) } catch CloudError.notFound { taken = [] }
      let stream = try await client.stream(job)
      defer { try? stream.file.close() }
      // What arrived the last time only counts for the same download, by its name and size, in the same folder.
      if let earlier = resumed,
        earlier.name != stream.name || earlier.size != stream.size || earlier.location.account != location.account
          || CloudPath.parent(earlier.location.path) != location.path
      {
        cloudNotes.discard(item.id) { [cloud] in cloud.drive($0) }
        resumed = nil
      }
      let path: String
      if let resumed {
        path = resumed.location.path
      } else {
        let reserved = reservedNames.values.filter { $0.account == location.account }.map(\.path)
          .filter { CloudPath.parent($0) == location.path }.map(CloudPath.name)
        path = CloudPath.join(location.path, CloudPath.available(stream.name, among: taken + reserved))
      }
      let place = CloudLocation(account: location.account, path: path)
      reservedNames[item.id] = place
      let checkpoint = resumed?.note.checkpoint
      let sink = try await drive.write(to: path, size: stream.size, resuming: checkpoint) { _ in }
      let replaying = await ReplayingWriter.make(sink.limited(by: cloud.uploadLimit), resuming: resumed?.note)
      writer = replaying
      target = (place, stream.name, stream.size)
      let notes = cloudNotes, id = item.id, name = stream.name, size = stream.size
      let sent = try await CloudPump.send(stream.file, to: replaying) {
        // Noted every few megabytes, so that it isn't sent again from its start if the app ends now.
        guard let note = await replaying.noteIfMoved() else { return }
        await notes.keep(note, at: place, name: name, size: size, for: id, moved: true)
      }
      try await client.finishStream(item.id)
      try await replaying.finish()
      writer = nil
      cloudNotes.remove(item.id)
      reservedNames[item.id] = nil
      // The service may have given it another free name, if its own was taken by the time it was complete.
      let arrived = await replaying.receipt?.path ?? path
      guard let index = index(of: item.id) else { return }
      items[index].state = .finished
      items[index].fraction = 1
      items[index].cloud = CloudLocation(account: location.account, path: arrived)
      items[index].totalBytes = sent
      settle(index)
      onCompletion?(items[index])
    } catch {
      reservedNames[item.id] = nil
      client.cancel(item.id)
      // When the download itself went wrong, that says more than the upload ending early.
      var reason = error
      do { try await client.finishStream(item.id) } catch let problem as MediaError where problem != .cancelled && !(error is CloudError) {
        reason = problem
      } catch {}
      // A service that forgot what had arrived, or a download that came out differently, goes again from its start soon.
      var isLost = error is ReplayingWriter.Changed
      if resumed != nil, case CloudError.notFound = error { isLost = true }
      // What arrived stays at the service to go on from, when it stopped for something that passes by itself, was paused, or
      // the app closes. Otherwise nothing would go on from it, so it's removed there.
      let current = items.first { $0.id == item.id }
      let passes = (reason as? MediaError)?.isTemporary == true || (reason as? CloudError)?.isTemporary == true
      let keeps = !isLost && current != nil && (cloudNotes.isClosing || current?.state == .paused || current?.isRunning == true && passes)
      if let writer, let target {
        if keeps, let note = await writer.note() {
          cloudNotes.keep(note, at: target.place, name: target.name, size: target.size, for: item.id, moved: false)
        } else {
          await writer.cancel()
          cloudNotes.forget(item.id)
        }
      } else if !keeps, resumed != nil {
        cloudNotes.discard(item.id) { [cloud] in cloud.drive($0) }
      }
      if isLost { reason = CloudError.busy }
      failed(item, reason)
    }
    changed()
  }

  /// Asked once, when a tenth of it is there. What goes to the cloud passes through without being kept.
  private func findOutWhetherItPlays(_ index: Int) {
    let item = items[index]
    guard item.isPartPlayable == nil, item.stream == nil, item.cloud == nil, item.totalBytes != nil, (item.fraction ?? 0) >= MediaItem.enough else { return }
    items[index].isPartPlayable = false
    Task {
      let isPlayable = await client.partial(item.id) != nil
      if isPlayable, let index = self.index(of: item.id) { items[index].isPartPlayable = true }
    }
  }

  private func settle(_ index: Int) {
    items[index].bytesPerSecond = 0
    items[index].eta = nil
  }

  private func handle(_ event: MediaEvent) {
    switch event {
    case .downloading(let id, let progress):
      guard let index = index(of: id), items[index].isRunning else { return }
      items[index].state = .downloading
      items[index].fraction = progress.fraction
      items[index].receivedBytes = progress.receivedBytes
      items[index].totalBytes = progress.totalBytes
      items[index].bytesPerSecond = progress.bytesPerSecond
      items[index].eta = progress.eta
      if progress.bytesPerSecond > 0 { interrupted[id] = nil }
      findOutWhetherItPlays(index)
      onChange?()
    case .converting(let id):
      guard let index = index(of: id), items[index].isRunning, items[index].state != .converting else { return }
      items[index].state = .converting
      settle(index)
      onChange?()
    }
  }

  /// Lets the helper quit once there's nothing for it to do.
  private func scheduleDisconnect() {
    idle?.cancel()
    guard tasks.isEmpty, lookups == 0 else { return }
    idle = Task { [weak self] in
      try? await Task.sleep(for: Self.idleDelay)
      guard !Task.isCancelled, let self, self.tasks.isEmpty, self.lookups == 0 else { return }
      self.client.disconnect()
    }
  }

  /// The connection came back, so nothing has to wait any longer.
  func networkRestored() {
    guard !interrupted.isEmpty else { return }
    interrupted = interrupted.mapValues { ($0.count, .distantPast) }
    startNext()
  }

  /// Stops the helper. Unfinished downloads continue the next time the app opens.
  func shutdown() {
    save()
    // What's on its way to the cloud stays there, to go on from the next time.
    cloudNotes.closing()
    client.disconnect()
  }

  // MARK: Saving

  #if !os(macOS)
  /// iOS may stop the app at any time once it's in the background.
  func persist() { save() }
  #endif

  private func changed() {
    save()
    onChange?()
  }

  private func save() {
    guard !isShowingSamples else { return }
    SavedList.save(items.isEmpty ? nil : items, to: storageURL)
  }

  private func saveOptions() {
    UserDefaults.standard.set(try? JSONEncoder().encode(options), forKey: "mediaOptions")
  }

  #if DEBUG
  /// Sample data for interface review.
  func showSamples(withProblem: Bool = true) {
    isShowingSamples = true
    var audio = MediaOptions()
    audio.kind = .audio
    let folder = FolderAccess.defaultDownloadsFolder.path
    var first = MediaItem(
      url: "https://example.org/1", title: "Big Buck Bunny – 60 fps 4K", author: "Blender", duration: 635,
      thumbnail: "https://i.ytimg.com/vi/aqz-KE-bpKQ/hqdefault.jpg", options: MediaOptions(),
      isCompatible: true, folder: folder, state: .downloading, fraction: 0.58, receivedBytes: 181_000_000, totalBytes: 312_976_000)
    first.bytesPerSecond = 9_400_000
    first.eta = 14
    items = [
      first,
      MediaItem(
        url: "https://example.org/2", title: "Sprite Fright – Soundtrack", author: "Blender Studio", duration: 214,
        thumbnail: "https://i.ytimg.com/vi/_cMxraX_5RE/hqdefault.jpg", options: audio,
        isCompatible: true, folder: folder, state: .converting, fraction: 1, receivedBytes: 8_100_000, totalBytes: 8_100_000),
      MediaItem(
        url: "https://example.org/3", title: "Spring – Open Movie", author: "Blender Studio", duration: 464,
        thumbnail: "https://i.ytimg.com/vi/WhWc3b3KhnY/hqdefault.jpg", options: MediaOptions(),
        isCompatible: true, folder: folder, state: .finished, fraction: 1, totalBytes: 148_300_000, file: folder + "/Spring.mp4"),
      MediaItem(
        url: "https://example.org/4", title: "A Private Video", options: MediaOptions(), isCompatible: true, folder: folder, state: .failed,
        error: .needsSignIn),
    ]
    if !withProblem { items.removeLast() }
    onChange?()
  }
  #endif
}

extension MediaError {
  /// What went wrong, in the person's language.
  var message: String {
    switch self {
    case .invalidURL: String(localized: "That isn’t a web address.")
    case .unsupportedSite: String(localized: "There’s no video or audio that can be downloaded at this address.")
    case .notMedia: String(localized: "Swirl can’t find any video or audio in this file. It may be damaged, or of a kind that Swirl doesn’t know.")
    case .unavailable: String(localized: "This video isn’t available. It may have been removed or blocked in your region.")
    case .protected: String(localized: "This video is copy-protected and can’t be downloaded.")
    case .needsSignIn: String(localized: "The site only shows this to people who are signed in.")
    case .network: String(localized: "The site couldn’t be reached. Check your internet connection and try again.")
    case .toolsMissing: String(localized: "Swirl’s download tools are missing. Reinstall the app to fix this.")
    case .notStreamable: String(localized: "This site doesn’t offer a version that can play while it downloads. You can play it when it’s done.")
    case .cancelled: String(localized: "The download was stopped.")
    case .other(let reason): reason
    case .route(let reason, _): reason
    }
  }
}
