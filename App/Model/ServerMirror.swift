import CloudStorage
import Foundation
import MediaKit
import Observation
import RemoteKit
import RemoteModel
import TorrentEngine

/// A paired server's feeds and their rules, video and audio, cloud connections and uploads, and settings, in copies of this
/// device's own stores that the screens show instead while the server is. The copies keep nothing on this device:
/// their files go to a folder of their own that's emptied first, and their settings to a domain of their own. Every change goes
/// to the server as the Android bridge's method (Docs/MOBILE.md), shows at once, and is taken back when the server refuses.
/// What can't be done from afar says so (`ServerLinkError`).
@MainActor
final class ServerMirror {
  let link: ServerLink
  let settings: AppSettings
  let cloud: CloudStore
  let uploads: CloudUploads
  let feeds: FeedStore
  let media: MediaStore
  /// Its categories, folders kept in step and unfinished uploads (ServerMirror+Lists.swift).
  let lists: ServerMirrorLists
  /// Its web downloads (ServerMirror+Web.swift).
  let webDownloads: ServerMirrorWeb
  /// What its cloud connections can do besides listing (ServerMirror+Cloud.swift).
  let cloudAbilities: ServerCloudAbilities
  /// Its route, watched folders, backups, moving in, bans, history and diagnostics (ServerMirror+Pages.swift).
  let pages: ServerMirrorPages

  /// The server's states as they came, so that one that didn't change isn't read again.
  private var applied: [String: JSONValue] = [:]
  /// What the server's states say, in this device's types, before this device's changes.
  private var server = Shown()
  /// This device's changes that the server hasn't shown yet.
  private var changes = ShownChanges<Shown, Topic>()
  /// The server's own settings as it last sent them, which the copy is compared with.
  private var serverSettings: [String: JSONValue] = [:]
  private var isApplyingSettings = false
  private var isEnded = false
  private let scratch: URL
  /// The streams that `playback` opened there for files, by the address it gave this device's player. `CloudPlayback` closes
  /// a playlist's itself when its player stops, but not a file's, which would stay open there for hours.
  private var fileStreams: [URL: ServerStream] = [:]
  /// The addresses of the playlists it gave, which end with the copies too.
  private var playlists: Set<URL> = []

  enum Topic: Hashable { case feeds, rules, media, uploads, cloud }

  struct Shown {
    var feeds: [Feed] = []
    var items: [UUID: [FeedItem]] = [:]
    var isRefreshing = false
    var lastError: String?
    var rules: [FeedRule] = []
    var history: [FeedHistoryEntry] = []
    var waiting: [FeedWaiting] = []
    var stats: [UUID: FeedRuleStats] = [:]
    var ruleProblems: [UUID: String] = [:]
    var media: [MediaItem] = []
    var uploads: [CloudUploads.Item] = []
    var done: [CloudUploads.Finished] = []
    var finishedUploads = 0
    var uploadsHeld = false
    var comparing: Set<UUID> = []
    /// Those that the server can read back and compare.
    var comparable: Set<UUID> = []
    var comparisonProblems: [UUID: String] = [:]
    var accounts: [CloudAccount] = []
  }

  /// The domain of the copy's settings. Neither the app's own nor the global one, for which there would be none.
  static let settingsSuite = "\(Bundle.main.bundleIdentifier ?? "app.bitrig.swirl").server-mirror"

  init?(link: ServerLink, store: TorrentStore) {
    guard let defaults = UserDefaults(suiteName: Self.settingsSuite) else { return nil }
    // Whatever an earlier server left there.
    defaults.removePersistentDomain(forName: Self.settingsSuite)
    scratch = FileManager.default.temporaryDirectory.appending(path: "Server Mirror", directoryHint: .isDirectory)
    try? FileManager.default.removeItem(at: scratch)
    self.link = link
    settings = AppSettings(defaults: defaults)
    cloud = CloudStore(url: scratch.appending(path: "Cloud.vault"), isServers: true)
    uploads = CloudUploads(cloud: cloud, storageURL: scratch.appending(path: "Uploads.json"))
    feeds = FeedStore(store: store, storageURL: scratch.appending(path: "Feeds.json"))
    media = MediaStore(settings: settings, cloud: cloud, storageURL: scratch.appending(path: "Media.json"))
    lists = ServerMirrorLists(link: link, store: store, settings: settings, cloud: cloud, folder: scratch)
    webDownloads = ServerMirrorWeb(link: link, store: store, cloud: cloud, folder: scratch)
    cloudAbilities = ServerCloudAbilities(link: link)
    pages = ServerMirrorPages(link: link, settings: settings)
    cloud.server = self
    uploads.server = self
    feeds.server = self
    feeds.rules.server = self
    media.server = self
    // This device's own settings, on the pages that show the server's too: they stay this device's both ways.
    settings.copyDeviceSettings(from: store.settings)
    take(link.states)
    watchSettings()
    watchDeviceSettings(store.settings, into: settings)
    watchDeviceSettings(settings, into: store.settings)
  }

  /// Copies this device's own settings from one copy to the other whenever they change there.
  private func watchDeviceSettings(_ source: AppSettings, into target: AppSettings) {
    guard !isEnded else { return }
    withObservationTracking { source.readDeviceSettings() } onChange: { [weak self, weak source, weak target] in
      Task { @MainActor [weak self, weak source, weak target] in
        guard let self, let source, let target, !self.isEnded else { return }
        target.copyDeviceSettings(from: source)
        self.watchDeviceSettings(source, into: target)
      }
    }
  }

  /// Ends the copies: nothing they show is kept, and what `playback` gave ends, here and there. The players that showed the
  /// server's files close as those leave the screens, and then they may not reach these copies any more to let go of them.
  func end() {
    isEnded = true
    lists.end()
    webDownloads.end()
    pages.end()
    let addresses = Array(fileStreams.keys) + playlists, streams = Array(fileStreams.values), serving = cloud.playback
    fileStreams = [:]
    playlists = []
    Task {
      for address in addresses { await serving.stop(address) }
      for stream in streams { await stream.close() }
    }
    try? FileManager.default.removeItem(at: scratch)
    UserDefaults(suiteName: Self.settingsSuite)?.removePersistentDomain(forName: Self.settingsSuite)
  }

  /// Whether this device may change the server's settings: `manage`.
  var canChangeSettings: Bool { link.allows("settings.set") }

  // MARK: States

  /// Puts in the server's newest states. One that can't be read leaves the last one shown.
  func take(_ states: [String: JSONValue]) {
    settle()
    var changed: Set<Topic> = []
    if let value = fresh("feeds", states) {
      if let decoded = try? RemoteStates.feeds(value, feed: Feed.self, item: FeedItem.self) {
        server.feeds = decoded.feeds
        server.items = decoded.items
        server.isRefreshing = decoded.isRefreshing
        // Shown once when it's new: the screens clear it, and the server keeps it until the next look.
        if decoded.lastError != server.lastError { feeds.lastError = decoded.lastError }
        server.lastError = decoded.lastError
        changed.insert(.feeds)
      }
    }
    if let value = fresh("feedRules", states) {
      if let decoded = try? RemoteStates.feedRules(value, history: FeedHistoryEntry.self, waiting: FeedWaiting.self) {
        server.rules = decoded.rules
        server.history = decoded.history
        server.waiting = decoded.waiting
        server.ruleProblems = decoded.problems
        server.stats = Dictionary(
          uniqueKeysWithValues: decoded.rules.map { ($0.id, FeedRuleStats(lastMatched: decoded.lastMatched[$0.id], downloads: decoded.downloads[$0.id])) })
        changed.insert(.rules)
      }
    }
    if let value = fresh("media", states) {
      if let decoded = try? RemoteStates.media(value, as: MediaItem.self) {
        server.media = Self.mediaItems(decoded.values, value)
        changed.insert(.media)
      }
    }
    if let value = fresh("uploads", states) {
      if let decoded = try? RemoteStates.uploads(value) {
        server.uploads = decoded.items.compactMap(Self.upload)
        server.done = decoded.done.compactMap(Self.finished)
        server.finishedUploads = decoded.finished
        server.uploadsHeld = decoded.isHeld
        server.comparing = Set(decoded.done.filter(\.isComparing).map(\.id))
        server.comparable = Set(decoded.done.filter(\.canCompare).map(\.id))
        server.comparisonProblems = Dictionary(decoded.done.compactMap { done in done.problem.map { (done.id, $0) } }, uniquingKeysWith: { first, _ in first })
        changed.insert(.uploads)
      }
    }
    if let value = fresh("cloud", states) {
      if let decoded = try? RemoteStates.cloud(value) {
        server.accounts = decoded.accounts.compactMap(Self.account)
        cloudAbilities.take(server.accounts.filter { $0.retired == nil }.map(\.id))
        changed.insert(.cloud)
      }
    }
    if let value = fresh("settings", states), case .object(let all) = value { takeSettings(all) }
    publish(changed)
    lists.take(states)
    webDownloads.take(states)
    pages.take(states)
  }

  /// The state if it's new, and notes it.
  private func fresh(_ topic: String, _ states: [String: JSONValue]) -> JSONValue? {
    guard let value = states[topic], value != applied[topic] else { return nil }
    applied[topic] = value
    return value
  }

  /// Shows the server's states with this device's changes on top.
  private func publish(_ topics: Set<Topic>) {
    guard !topics.isEmpty else { return }
    let shown = changes.shown(over: server)
    if topics.contains(.feeds) { feeds.show(server: shown.feeds, items: shown.items, isRefreshing: shown.isRefreshing) }
    if topics.contains(.rules) {
      feeds.rules.show(server: shown.rules, history: shown.history, waiting: shown.waiting, stats: shown.stats, problems: shown.ruleProblems)
    }
    if topics.contains(.media) { media.show(server: shown.media) }
    if topics.contains(.uploads) {
      uploads.show(
        server: shown.uploads, done: shown.done, finished: shown.finishedUploads, isHeld: shown.uploadsHeld, comparing: shown.comparing,
        comparable: shown.comparable, problems: shown.comparisonProblems)
    }
    if topics.contains(.cloud) { cloud.show(server: shown.accounts) }
  }

  /// Drops the changes that the server confirmed a while ago, and those that never got an answer.
  private func settle() { changes.settle(at: Date()) }

  // MARK: Calls

  /// Calls one of the bridge's methods there, with a change that shows at once and goes again if the server refuses.
  @discardableResult
  func perform(_ method: String, _ arguments: [String: JSONValue] = [:], changing topics: Set<Topic> = [], _ change: ((inout Shown) -> Void)? = nil)
    -> Task<JSONValue?, Never>
  {
    let number = change.map { add($0, topics) }
    return Task {
      do {
        let answer = try await link.call(method, .object(arguments))
        if let number { confirm(number) }
        return answer
      } catch {
        if let number { refuse(number) }
        link.report(error)
        return nil
      }
    }
  }

  /// The same, for callers that wait for the answer and say themselves what went wrong.
  @discardableResult
  func call(_ method: String, _ arguments: [String: JSONValue] = [:], changing topics: Set<Topic> = [], _ change: ((inout Shown) -> Void)? = nil)
    async throws -> JSONValue
  {
    let number = change.map { add($0, topics) }
    do {
      let answer = try await link.call(method, .object(arguments))
      if let number { confirm(number) }
      return answer
    } catch {
      if let number { refuse(number) }
      throw error
    }
  }

  private func add(_ change: @escaping (inout Shown) -> Void, _ topics: Set<Topic>) -> Int {
    let id = changes.add(topics, at: Date(), change)
    publish(topics)
    return id
  }

  private func confirm(_ id: Int) { changes.confirm(id, at: Date()) }

  private func refuse(_ id: Int) { publish(changes.refuse(id)) }

  /// Says that something only works on the device itself, or on the server.
  func notHere(_ error: ServerLinkError) { link.report(error) }

  // MARK: Feeds

  func addFeed(_ url: URL, filter: String) async {
    do { try await call("feed.add", ["url": .string(url.absoluteString), "filter": .string(filter)]) } catch { feeds.lastError = error.localizedDescription }
  }

  func removeFeed(_ id: UUID) {
    perform("feed.remove", ["id": .string(id.uuidString)], changing: [.feeds]) { shown in
      shown.feeds.removeAll { $0.id == id }
      shown.items[id] = nil
    }
  }

  func setFeedFilter(_ id: UUID, _ filter: String) {
    perform("feed.setFilter", ["id": .string(id.uuidString), "filter": .string(filter)], changing: [.feeds]) { shown in
      if let index = shown.feeds.firstIndex(where: { $0.id == id }) { shown.feeds[index].autoDownloadFilter = filter }
    }
  }

  func setFeedInterval(_ id: UUID, _ seconds: TimeInterval?) {
    var arguments: [String: JSONValue] = ["id": .string(id.uuidString)]
    if let seconds { arguments["seconds"] = JSONValue(seconds) }
    perform("feed.setInterval", arguments, changing: [.feeds]) { shown in
      if let index = shown.feeds.firstIndex(where: { $0.id == id }) { shown.feeds[index].interval = seconds }
    }
  }

  func refreshFeeds(_ id: UUID?) async {
    do {
      if let id { try await call("feed.refresh", ["id": .string(id.uuidString)]) } else { try await call("feed.refreshAll") }
    } catch {
      feeds.lastError = error.localizedDescription
    }
  }

  func refreshDueFeeds() async { _ = try? await call("feed.refreshDue") }

  func downloadFeedItem(_ item: FeedItem) {
    let task = perform("feed.download", ["feedID": .string(item.feedID.uuidString), "itemID": .string(item.id)], changing: [.feeds]) { shown in
      Self.change(item, in: &shown) { $0.isDownloaded = true }
    }
    Task {
      // A page or a film isn't a torrent: the server names it, and its Downloads add it.
      guard let answer = await task.value, let page = answer["media"]?.stringValue else { return }
      link.report(ServerLinkError.videoPage(page))
    }
  }

  func markFeedItem(_ item: FeedItem, read: Bool) {
    perform("feed.markRead", ["feedID": .string(item.feedID.uuidString), "itemID": .string(item.id), "read": .bool(read)], changing: [.feeds]) { shown in
      Self.change(item, in: &shown) { $0.isRead = read }
    }
  }

  func markAllFeedItemsRead(_ feedID: UUID?) {
    var arguments: [String: JSONValue] = [:]
    if let feedID { arguments["id"] = .string(feedID.uuidString) }
    perform("feed.markAllRead", arguments, changing: [.feeds]) { shown in
      for id in feedID.map({ [$0] }) ?? Array(shown.items.keys) {
        shown.items[id] = shown.items[id]?.map { item in
          var item = item
          item.isRead = true
          return item
        }
      }
    }
  }

  func setFeedLogin(_ id: UUID, username: String, password: String, cookie: String) async throws {
    // The server keeps it in its own encrypted store, and never sends it back.
    try await call("feed.login.set", ["id": .string(id.uuidString), "username": .string(username), "password": .string(password), "cookie": .string(cookie)])
  }

  func removeFeedLogin(_ id: UUID) async throws { try await call("feed.login.remove", ["id": .string(id.uuidString)]) }

  /// OPML read on this device, which the server adds. Its feeds show once they're there.
  func importFeeds(_ data: Data) throws -> FeedImport {
    guard data.count <= 8 << 20 else { throw LimitedLoader.Problem.tooLarge }
    perform("feed.opml.import", ["text": .string(String(decoding: data, as: UTF8.self))])
    return FeedImport()
  }

  func saveRule(_ rule: FeedRule, applyingNow: Bool) throws -> FeedRule {
    // A pattern that can't be used is refused here, with the reason, as this device's own rules are (`FeedRuleStore.save`).
    let rule = rule.tidied
    if let problem = rule.problems.first { throw FeedRuleProblem.pattern(problem) }
    guard let form = Self.json(rule) else { throw ServerLinkError.unreadable }
    perform("feed.rule.save", ["rule": form, "applyNow": .bool(applyingNow)], changing: [.rules]) { shown in
      if let index = shown.rules.firstIndex(where: { $0.id == rule.id }) { shown.rules[index] = rule } else { shown.rules.append(rule) }
    }
    return rule
  }

  func removeRule(_ id: UUID) {
    perform("feed.rule.remove", ["id": .string(id.uuidString)], changing: [.rules]) { $0.rules.removeAll { $0.id == id } }
  }

  func setRuleEnabled(_ id: UUID, _ isOn: Bool) {
    perform("feed.rule.setEnabled", ["id": .string(id.uuidString), "on": .bool(isOn)], changing: [.rules]) { shown in
      if let index = shown.rules.firstIndex(where: { $0.id == id }) { shown.rules[index].isEnabled = isOn }
    }
  }

  func moveRule(_ id: UUID, to position: Int) {
    perform("feed.rule.move", ["id": .string(id.uuidString), "to": .integer(Int64(position))], changing: [.rules]) { shown in
      guard let from = shown.rules.firstIndex(where: { $0.id == id }) else { return }
      let rule = shown.rules.remove(at: from)
      shown.rules.insert(rule, at: min(max(position, 0), shown.rules.count))
    }
  }

  func resetEpisodes(_ id: UUID) { perform("feed.rule.resetEpisodes", ["id": .string(id.uuidString)]) }

  func clearHistory(rule: UUID?) {
    var arguments: [String: JSONValue] = [:]
    if let rule { arguments["id"] = .string(rule.uuidString) }
    perform("feed.rule.clearHistory", arguments, changing: [.rules]) { shown in
      if let rule { shown.history.removeAll { $0.rule == rule } } else { shown.history.removeAll() }
    }
  }

  /// What a rule would take among the server's items, as the server decides it, with what its rules took before.
  func preview(_ rule: FeedRule) async -> [FeedPreviewEntry] {
    guard let form = Self.json(rule), let answer = try? await call("feed.rule.preview", ["rule": form]) else { return [] }
    return (try? RemoteStates.list(answer["entries"], as: FeedPreviewEntry.self, limit: RemoteStates.maximumFeedItems * 10, at: "entries"))?.values ?? []
  }

  private static func change(_ item: FeedItem, in shown: inout Shown, _ edit: (inout FeedItem) -> Void) {
    guard var list = shown.items[item.feedID], let index = list.firstIndex(where: { $0.id == item.id }) else { return }
    edit(&list[index])
    shown.items[item.feedID] = list
  }

  // MARK: Video and audio

  func mediaInfo(_ link: String) async throws -> MediaInfo {
    let answer = try await call("media.info", ["url": .string(link)])
    do { return try JSONDecoder.seconds.decode(MediaInfo.self, from: answer.serialized) } catch { throw ServerLinkError.unreadable }
  }

  /// Adds it there, to the server's usual place or to a folder of one of its cloud connections. A folder on this device means
  /// nothing there.
  func addMedia(_ address: String, info: MediaInfo, options: MediaOptions, location: SaveLocation) {
    guard let info = Self.json(info), let form = Self.json(options) else { return link.report(ServerLinkError.unreadable) }
    var arguments: [String: JSONValue] = ["url": .string(address), "info": info, "options": form]
    if case .cloud(let place) = location, server.accounts.contains(where: { $0.id == place.account }) {
      arguments["save"] = ["cloud": ["account": .string(place.account.uuidString), "path": .string(place.path)]]
    }
    perform("media.add", arguments)
  }

  func mediaCall(_ method: String, _ id: String) {
    perform(method, ["id": .string(id)], changing: [.media]) { shown in
      guard let index = shown.media.firstIndex(where: { $0.id == id }) else { return }
      switch method {
      case "media.pause":
        if shown.media[index].isActive { shown.media[index].state = .paused }
        shown.media[index].bytesPerSecond = 0
      case "media.resume": if [.paused, .failed].contains(shown.media[index].state) { shown.media[index].state = .waiting }
      default: break
      }
    }
  }

  func removeMedia(_ id: String) {
    perform("media.remove", ["id": .string(id)], changing: [.media]) { $0.media.removeAll { $0.id == id } }
  }

  func removeMediaWithFile(_ id: String) async throws {
    try await call("media.remove", ["id": .string(id), "deleteFile": true], changing: [.media]) { $0.media.removeAll { $0.id == id } }
  }

  func removeFinishedMedia() {
    perform("media.removeFinished", changing: [.media]) { $0.media.removeAll { $0.state == .finished } }
  }

  /// An address for this device's player, through the connection.
  func mediaStream(_ id: String) async throws -> URL {
    let item = server.media.first { $0.id == id }
    return try await playback("media.playURL", ["id": .string(id)], size: item?.state == .finished ? item?.totalBytes : nil)
  }

  // MARK: Playing

  /// Asks the server to play something (`torrent.streamURL`, `media.playURL`, `cloud.playURL`), and gives this device's player
  /// an address on this device that reads it through the connection, with seeking: `cloud.playback` serves it. The stream it
  /// opened there stays open until `stopPlaying` or `end`, and closes at once if nothing gets to play it.
  func playback(_ method: String, _ arguments: [String: JSONValue], size known: Int64?) async throws -> URL {
    try await playback(answer: try await call(method, arguments), size: known)
  }

  /// The same with what the server answered, also when it converts (ServerMirror+Converting.swift).
  func playback(answer: JSONValue, size known: Int64?) async throws -> URL {
    guard let address = answer["url"]?.stringValue else { throw ServerLinkError.unreadable }
    guard let id = RemoteStream.id(in: address) else {
      // A website's address, which this device reaches by itself.
      guard let url = URL(string: address), ["http", "https"].contains(url.scheme?.lowercased()) else { throw ServerLinkError.unreadable }
      return url
    }
    let type = answer["stream"]?["type"]?.stringValue ?? answer["type"]?.stringValue
    let name = answer["stream"]?["name"]?.stringValue ?? "file"
    // A playlist, such as a video that the server still converts, names its parts next to itself: they're read through the
    // connection too, and the playlist anew each time the player asks, since it grows.
    if type?.lowercased() == "application/vnd.apple.mpegurl" || name.lowercased().hasSuffix(".m3u8") {
      let playlist = ServerPlaylist(link: link, id: id)
      let url: URL
      do { url = try await cloud.playback.address(forPlaylist: name, from: playlist) } catch {
        await playlist.close()
        throw error
      }
      // Stopping its address here closes it there too.
      guard !isEnded else {
        await cloud.playback.stop(url)
        throw RemoteError.closed
      }
      playlists.insert(url)
      return url
    }
    let stream = ServerStream(link: link, id: id)
    let url: URL
    do {
      var size = known
      if size == nil { size = try await stream.size() }
      guard let length = size, length > 0 else { throw ServerLinkError.notYet }
      url = try await cloud.playback.address(for: CloudItem(path: name, isFolder: false, size: length), on: stream, isForPlayer: true, type: type)
    } catch {
      // Nothing plays it, so it doesn't stay open there.
      await stream.close()
      throw error
    }
    // The copies ended meanwhile, and with them what they played.
    guard !isEnded else {
      await cloud.playback.stop(url)
      await stream.close()
      throw RemoteError.closed
    }
    fileStreams[url] = stream
    return url
  }

  /// A torrent's file, while it downloads there.
  func playTorrent(_ id: TorrentID, file: Int, size: Int64?) async throws -> URL {
    try await playback("torrent.streamURL", ["id": .string(id.rawValue), "index": .integer(Int64(file))], size: size)
  }

  /// Lets go of what a player played from these copies: its address here, and the stream it read there.
  func stopPlaying(_ address: URL) {
    let stream = fileStreams.removeValue(forKey: address)
    playlists.remove(address)
    Task {
      await cloud.playback.stop(address)
      await stream?.close()
    }
  }

  // MARK: Cloud

  /// The server's connection, which lists, makes folders, deletes and plays there, and renames, moves, copies, links, searches
  /// and says its free space where its service can and the rights allow (ServerMirror+Cloud.swift). Its credentials never
  /// leave the server.
  func drive(_ id: UUID) -> (any CloudDrive)? {
    guard server.accounts.contains(where: { $0.id == id }) else { return nil }
    var drive = ServerDrive(link: link, account: id)
    drive.abilities = cloudAbilities.of(id)
    return drive
  }

  func removeConnection(_ id: UUID) async throws {
    try await call("cloud.remove", ["id": .string(id.uuidString)], changing: [.cloud]) { $0.accounts.removeAll { $0.id == id } }
  }

  func uploadCall(_ method: String, _ id: UUID) {
    perform(method, ["id": .string(id.uuidString)], changing: [.uploads]) { shown in
      if method == "cloud.cancelUpload" { shown.uploads.removeAll { $0.id == id } }
      if method == "cloud.retryUpload", let index = shown.uploads.firstIndex(where: { $0.id == id }) { shown.uploads[index].problem = nil }
    }
  }

  /// Reads a file that arrived in the server's cloud back from its service, there, and compares it with what was sent.
  func compareUpload(_ id: UUID) {
    guard link.allows("uploads.compare") else { return link.report(RemoteError.forbidden) }
    perform("uploads.compare", ["id": .string(id.uuidString)], changing: [.uploads]) { shown in
      shown.comparing.insert(id)
      shown.comparisonProblems[id] = nil
    }
  }

  /// Forgets what arrived in one of the server's connections, as the server does: not those it's comparing now. The files stay.
  func clearUploads(in account: UUID) {
    guard link.allows("uploads.clear") else { return link.report(RemoteError.forbidden) }
    perform("uploads.clear", ["id": .string(account.uuidString)], changing: [.uploads]) { shown in
      let comparing = shown.comparing
      shown.done.removeAll { $0.location.account == account && !comparing.contains($0.id) }
    }
  }

  /// What seeding from the cloud would read from the services there, as the server counts it for the page that turns it on,
  /// or nil while it can't say, such as an older server.
  func cloudSeedingEstimate() async -> CloudSeedingEstimate? {
    guard link.allows("cloudSeeding.estimate"), let answer = try? await link.call("cloudSeeding.estimate") else { return nil }
    return Self.estimate(in: answer)
  }

  /// {transfers, size, reading, monthAtUploadLimit?}, as whole numbers that aren't negative. Nil for any other answer.
  static func estimate(in answer: JSONValue) -> CloudSeedingEstimate? {
    func count(_ value: JSONValue?) -> Int64? {
      switch value {
      case .integer(let number)? where number >= 0: number
      case .double(let number)? where number.isFinite && number >= 0 && number < 9e18: Int64(number)
      default: nil
      }
    }
    guard let transfers = count(answer["transfers"]), let size = count(answer["size"]), let reading = count(answer["reading"]) else { return nil }
    return CloudSeedingEstimate(transfers: Int(clamping: transfers), size: size, reading: reading, monthAtUploadLimit: count(answer["monthAtUploadLimit"]))
  }

  // MARK: Settings

  private func takeSettings(_ all: [String: JSONValue]) {
    serverSettings = RemoteSettings.servers(all)
    isApplyingSettings = true
    settings.take(server: serverSettings)
    isApplyingSettings = false
  }

  /// Sends what the person changed in the copy's settings, a moment after the last change, as one `settings.set`.
  private func watchSettings() {
    guard !isEnded else { return }
    _ = withObservationTracking { settings.serverValues() } onChange: { [weak self] in
      Task { @MainActor [weak self] in
        try? await Task.sleep(for: .milliseconds(400))
        self?.settingsChanged()
        self?.watchSettings()
      }
    }
  }

  private func settingsChanged() {
    guard !isApplyingSettings, !isEnded else { return }
    let values = settings.serverValues()
    // Only what the server has: an older one refuses a name it doesn't know. Its cloud place is left out while it has none,
    // and saying it does is what moves its new transfers into the cloud.
    var changed = RemoteSettings.changes(from: serverSettings, to: values).filter {
      (serverSettings[$0.key] != nil || $0.key == "downloadCloud") && !JSONValue.same($0.value, serverSettings[$0.key])
    }
    // Back from the cloud to its folder, which may be the one it had before: the bridge takes a null for that.
    if serverSettings["downloadCloud"] != nil, values["downloadCloud"] == nil { changed["downloadCloud"] = .null }
    guard !changed.isEmpty else { return }
    guard canChangeSettings else {
      // Shown as the server has them again.
      takeSettings(serverSettings)
      return link.report(RemoteError.forbidden)
    }
    // The server's own folder for its automatic backups goes as a null: an empty path isn't one that other devices may name
    // (RemoteKit's Rights.swift), and the bridge takes a null for it. The server has an empty one then, as kept here.
    var sending = changed
    if sending["backupFolderPath"]?.stringValue?.isEmpty == true { sending["backupFolderPath"] = .null }
    let before = serverSettings, sent = sending
    serverSettings.merge(changed) { _, new in new }
    serverSettings = serverSettings.filter { $0.value != .null }
    Task {
      do {
        try await link.call("settings.set", .object(sent))
      } catch {
        takeSettings(before)
        link.report(error)
      }
    }
  }

  // MARK: Reading

  /// The server's video and audio as this device shows them: never with its addresses on the server itself, and playable
  /// when the server says so.
  static func mediaItems(_ items: [MediaItem], _ state: JSONValue) -> [MediaItem] {
    let extras = Dictionary(
      (state["items"]?.arrayValue ?? []).compactMap { item -> (String, JSONValue)? in item["id"]?.stringValue.map { ($0, item) } },
      uniquingKeysWith: { first, _ in first })
    return items.map { item in
      var item = item
      let extra = extras[item.id]
      item.stream = nil
      item.bytesPerSecond = max(extra?["bytesPerSecond"]?.doubleValue ?? 0, 0)
      item.eta = extra?["eta"]?.doubleValue.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
      item.isPartPlayable = extra?["canPlay"]?.boolValue
      return item
    }
  }

  private struct UploadForm: Encodable {
    var id: UUID
    var file: URL
    var location: CloudLocation
    var size: Int64
    var sent: Int64
    var problem: String?
    var problemName: String?
    var nextTry: Date?
  }

  private struct FinishedForm: Encodable {
    var id: UUID
    var location: CloudLocation
    var size: Int64
    var verification: String
    var date: Date
  }

  /// An upload of the server's, in the form this device keeps its own. Its file is the server's, which nothing here opens.
  static func upload(_ upload: RemoteStates.Upload) -> CloudUploads.Item? {
    let form = UploadForm(
      id: upload.id, file: URL(filePath: "/" + (upload.name.isEmpty ? "file" : upload.name)), location: CloudLocation(account: upload.account, path: upload.path),
      size: upload.size, sent: upload.sent, problem: upload.problem, problemName: upload.problemKind, nextTry: upload.nextTry)
    return try? JSONDecoder.seconds.decode(CloudUploads.Item.self, from: JSONEncoder.seconds.encode(form))
  }

  static func finished(_ done: RemoteStates.FinishedUpload) -> CloudUploads.Finished? {
    let form = FinishedForm(
      id: done.id, location: CloudLocation(account: done.account, path: done.path), size: done.size, verification: done.verification, date: Date())
    return try? JSONDecoder.seconds.decode(CloudUploads.Finished.self, from: JSONEncoder.seconds.encode(form))
  }

  /// A connection of the server's, with what its form shows and nothing that signs in. One of a service Swirl no longer works
  /// with is shown as that, so that it can be removed.
  static func account(_ account: RemoteStates.CloudAccount) -> CloudAccount? {
    guard let provider = CloudProvider(rawValue: account.provider), provider != .retired else {
      return CloudAccount(retired: account.provider, id: account.id, name: account.name, added: account.added)
    }
    let fields = Dictionary(account.shown.compactMap { name, value in CloudField(rawValue: name).flatMap { $0.isCredential ? nil : ($0, value) } }, uniquingKeysWith: { first, _ in first })
    var mirrored = CloudAccount(id: account.id, provider: provider, name: account.name, values: fields, added: account.added)
    // Whether the server encrypts its files is all that comes of that, never its passwords.
    mirrored.isEncryptedOnServer = account.isEncrypted
    return mirrored
  }

  static func json(_ value: some Encodable) -> JSONValue? {
    guard let data = try? JSONEncoder.seconds.encode(value) else { return nil }
    return try? JSONValue(parsing: data)
  }
}

/// One of a server's cloud connections, as this device's cloud screens use it: listing, folders, deleting and playing go to
/// the server, which holds the credentials, and so do renaming, moving, copying, links, searching and the free space
/// (ServerMirror+Cloud.swift). Files on this device can't go up through it.
struct ServerDrive: CloudDrive {
  let link: ServerLink
  let account: UUID
  /// What its service can do there, as far as this device's rights allow. Nothing beyond listing until the server said it.
  var abilities = ServerCloud.Abilities()
  private let streams: StreamIDs

  init(link: ServerLink, account: UUID) {
    self.link = link
    self.account = account
    streams = StreamIDs(link: link)
  }

  /// The streams a player opened for files of this connection, by path. `CloudPlayback` never closes a file's drive, but each
  /// player gets one of its own (`ServerMirror.drive`), which it lets go of when it stops: then they close there too.
  private actor StreamIDs {
    let link: ServerLink
    var byPath: [String: String] = [:]

    init(link: ServerLink) { self.link = link }

    func id(for path: String) -> String? { byPath[path] }

    /// The stream to read the path with: the one that another read opened meanwhile, if there is one, and then this one closes.
    func keep(_ id: String, for path: String) -> String {
      if let kept = byPath[path] {
        Self.close([id], on: link)
        return kept
      }
      if byPath.count >= 16 {
        Self.close(Array(byPath.values), on: link)
        byPath.removeAll()
      }
      byPath[path] = id
      return id
    }

    func all() -> [String] {
      defer { byPath = [:] }
      return Array(byPath.values)
    }

    deinit { Self.close(Array(byPath.values), on: link) }

    private static func close(_ ids: [String], on link: ServerLink) {
      guard !ids.isEmpty else { return }
      Task { @MainActor in
        for id in ids { _ = try? await link.call("stream.close", ["id": .string(id)]) }
      }
    }
  }

  func list(_ folder: String) async throws -> [CloudItem] {
    let answer = try await link.call("cloud.list", ["id": .string(account.uuidString), "path": .string(folder)])
    return try RemoteStates.list(answer["items"], as: CloudItem.self, limit: 100_000, at: "items").values
  }

  func createFolder(_ path: String) async throws {
    try await link.call("cloud.createFolder", ["id": .string(account.uuidString), "path": .string(path)])
  }

  func delete(_ item: CloudItem) async throws {
    try await link.call("cloud.delete", ["id": .string(account.uuidString), "path": .string(item.path)])
  }

  func write(to path: String, size: Int64?, resuming checkpoint: CloudCheckpoint?, progress: @escaping @Sendable (Int64) -> Void) async throws -> any CloudWriter {
    throw ServerLinkError.uploadHere
  }

  func read(_ item: CloudItem, range: Range<Int64>) async throws -> Data {
    var id = await streams.id(for: item.path)
    if id == nil {
      let answer = try await link.call("cloud.playURL", ["id": .string(account.uuidString), "path": .string(item.path)])
      guard let opened = answer["url"]?.stringValue.flatMap(RemoteStream.id(in:)) else { throw ServerLinkError.unreadable }
      id = await streams.keep(opened, for: item.path)
    }
    guard let id else { throw ServerLinkError.unreadable }
    return try await ServerStream(link: link, id: id).read(item, range: range)
  }

  func close() async {
    for id in await streams.all() { _ = try? await link.call("stream.close", ["id": .string(id)]) }
  }
}

/// One stream that the server opened for this device, read in pieces through the connection.
struct ServerStream: CloudDrive {
  let link: ServerLink
  let id: String

  /// The whole file's size, which the server says with every piece.
  func size() async throws -> Int64? { try await link.readStream(id, offset: 0, length: 1).size }

  func read(_ item: CloudItem, range: Range<Int64>) async throws -> Data {
    var data = Data()
    var offset = range.lowerBound
    while offset < range.upperBound {
      try Task.checkCancellation()
      let piece = try await link.readStream(id, offset: offset, length: Int(min(range.upperBound - offset, 1 << 20)))
      // Past the end there's nothing more.
      if piece.data.isEmpty { break }
      data.append(piece.data)
      offset += Int64(piece.data.count)
    }
    return data
  }

  func list(_ folder: String) async throws -> [CloudItem] { [] }
  func createFolder(_ path: String) async throws { throw CloudError.unsupported }
  func delete(_ item: CloudItem) async throws { throw CloudError.unsupported }
  func write(to path: String, size: Int64?, resuming checkpoint: CloudCheckpoint?, progress: @escaping @Sendable (Int64) -> Void) async throws -> any CloudWriter {
    throw CloudError.unsupported
  }

  func close() async { _ = try? await link.call("stream.close", ["id": .string(id)]) }
}

/// A playlist that the server opened for this device, and the parts it names next to itself, read in pieces through the
/// connection (`CloudPlayback.address(forPlaylist:from:)`).
struct ServerPlaylist: PlaylistSource {
  let link: ServerLink
  let id: String

  func read(part: String?, offset: Int64, length: Int) async throws -> PlaylistPiece {
    let piece = try await link.readStream(id, part: part, offset: offset, length: length)
    return PlaylistPiece(data: piece.data, size: piece.size)
  }

  func close() async { _ = try? await link.call("stream.close", ["id": .string(id)]) }
}

extension JSONEncoder {
  /// Dates as the bridge writes them.
  static var seconds: JSONEncoder {
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .secondsSince1970
    return encoder
  }
}

extension JSONDecoder {
  static var seconds: JSONDecoder {
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .secondsSince1970
    return decoder
  }
}

extension JSONValue {
  /// The same value, where a whole number and the same number with a point are one: JSON has only numbers.
  static func same(_ a: JSONValue?, _ b: JSONValue?) -> Bool {
    switch (a, b) {
    case (nil, nil): return true
    case (.integer(let x)?, .double(let y)?), (.double(let y)?, .integer(let x)?): return Double(x) == y
    case (.array(let x)?, .array(let y)?): return x.count == y.count && zip(x, y).allSatisfy { same($0, $1) }
    case (.object(let x)?, .object(let y)?): return x.count == y.count && x.allSatisfy { same($0.value, y[$0.key]) }
    default: return a == b
    }
  }
}

/// Something that finished or stopped on a paired server, for this device's notifications while Swirl runs. Only
/// the server's own events say it, and only names and the server's words are in them. Notifications while Swirl is closed need
/// a push service of the publisher's (`RemotePush`).
struct ServerNotice: Equatable {
  enum Kind: Equatable {
    case finished, failed
    /// Nothing is left to send to the cloud there: how many files arrived since the last time.
    case uploaded(count: Int)
  }

  let kind: Kind
  /// The transfer's or video's name, or what arrived in the cloud, with the server's.
  let name: String
  /// Why it stopped, in the server's words.
  let reason: String

  init?(_ topic: String, _ value: JSONValue, server: String) {
    let title: String?
    switch topic {
    case "completed":
      kind = .finished
      title = value["name"]?.stringValue
    case "mediaCompleted":
      kind = .finished
      title = value["title"]?.stringValue
    case "webCompleted":
      kind = .finished
      title = value["name"]?.stringValue
    case "failed", "mediaFailed", "webFailed":
      kind = .failed
      title = value["name"]?.stringValue
    case "uploadsFinished":
      // In the words this device uses for its own uploads (UploadNotice.swift). A count that makes no sense counts as one.
      let count = value["count"]?.intValue.flatMap { (1...1_000_000).contains($0) ? $0 : nil } ?? 1
      kind = .uploaded(count: count)
      title = UploadNotice.body(count: count, name: value["name"]?.stringValue ?? "")
    default: return nil
    }
    let clean = { (text: String) in String(text.filter { !$0.isNewline }.prefix(200)) }
    guard let title, !clean(title).isEmpty else { return nil }
    name = String(localized: "\(clean(title)) on “\(clean(server))”")
    reason = String((value["message"]?.stringValue ?? "").prefix(500))
  }
}
