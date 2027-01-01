import CloudStorage
import Foundation
import Observation
import OSLog
import TorrentEngine

struct Feed: Codable, Identifiable, Hashable {
  var id = UUID()
  var url: URL
  var title: String
  /// The words of the rule that was made from an earlier version's filter (`filterRule`), for the screens that show them.
  /// Earlier versions download by these themselves, so they're kept.
  var autoDownloadFilter: String = ""
  /// When it was last read.
  var lastRefreshed: Date?
  /// The site's own page.
  var homepage: URL?
  /// How often the person wants it looked at. Nil is the usual (`FeedSchedule.usual`).
  var interval: TimeInterval?
  /// How often the feed asks to be looked at: its `<ttl>`, `sy:updatePeriod` or `Cache-Control`.
  var askedInterval: TimeInterval?
  /// Hours (UTC) and days in which the feed says nothing changes.
  var skipHours: [Int]?
  var skipDays: [Int]?
  /// When it's looked at next.
  var nextRefresh: Date?
  /// When it was last asked, whether that worked or not.
  var lastChecked: Date?
  /// Errors in a row, each of which makes the break before the next look longer.
  var failures: Int?
  /// Why the last look didn't work.
  var problem: String?
  /// The server asked not to be asked again before then.
  var retryAfter: Date?
  /// What the server sent to recognize this version of the feed, for asking only for changes.
  var etag: String?
  var lastModified: String?
  /// A login for it is in the encrypted store.
  var hasLogin: Bool?
  /// The rule made from `autoDownloadFilter`.
  var filterRule: UUID?
  var added: Date?

  /// The break between two looks, as it's really kept.
  var refreshInterval: TimeInterval { FeedSchedule.interval(own: interval, asked: askedInterval) }
}

struct FeedItem: Codable, Identifiable, Hashable {
  var id: String
  var feedID: UUID
  var title: String
  var link: URL?
  /// What downloads it: a torrent file's address or a magnet link.
  var torrentURL: String?
  var published: Date?
  var size: Int64?
  var isRead = false
  var isDownloaded = false
  /// Set when a rule picked it but it couldn't be added yet, with how often that was tried.
  var attempts: Int?
  /// A magnet link, when the feed has one beside the torrent file.
  var magnetURI: String?
  var infoHash: String?
  var seeds: Int?
  var peers: Int?
  /// What the feed files it under.
  var categories: [String]?
  /// When Swirl first saw it.
  var firstSeen: Date?
  /// The rule that's adding it while it's tried, and the episodes that rule takes with it.
  var pickedBy: UUID?
  var episodeKeys: [String]?
  /// Why it couldn't be added the last time.
  var problem: String?

  /// Feeds can link to anything, also to other apps and files on this device. Only web pages are opened.
  var webPage: URL? { link.flatMap { ["http", "https"].contains($0.scheme?.lowercased()) ? $0 : nil } }

  /// As rules see it.
  var candidate: FeedCandidate {
    FeedCandidate(
      feed: feedID, item: id, title: title, size: size, seeds: seeds, categories: categories ?? [], published: published, firstSeen: firstSeen ?? published ?? .now,
      infoHash: infoHash, torrentURL: torrentURL, magnetURI: magnetURI, link: link?.absoluteString, isDownloaded: isDownloaded)
  }

  /// One that was only kept by a rule that waited for a better quality.
  init(_ candidate: FeedCandidate) {
    self.init(
      id: candidate.item, feedID: candidate.feed, title: candidate.title, link: candidate.link.flatMap(URL.init(string:)), torrentURL: candidate.torrentURL,
      published: candidate.published, size: candidate.size, magnetURI: candidate.magnetURI, infoHash: candidate.infoHash, seeds: candidate.seeds,
      categories: candidate.categories.isEmpty ? nil : candidate.categories, firstSeen: candidate.firstSeen)
  }

  init(
    id: String, feedID: UUID, title: String, link: URL? = nil, torrentURL: String? = nil, published: Date? = nil, size: Int64? = nil, isRead: Bool = false,
    isDownloaded: Bool = false, magnetURI: String? = nil, infoHash: String? = nil, seeds: Int? = nil, peers: Int? = nil, categories: [String]? = nil,
    firstSeen: Date? = nil
  ) {
    self.id = id
    self.feedID = feedID
    self.title = title
    self.link = link
    self.torrentURL = torrentURL
    self.published = published
    self.size = size
    self.isRead = isRead
    self.isDownloaded = isDownloaded
    self.magnetURI = magnetURI
    self.infoHash = infoHash
    self.seeds = seeds
    self.peers = peers
    self.categories = categories
    self.firstSeen = firstSeen
  }
}

/// What was moved in from a file.
struct FeedImport: Codable, Hashable, Sendable {
  var feeds = 0
  var rules = 0
  /// Ones that were there already, or that Swirl can't use.
  var skipped = 0
}

/// RSS and Atom subscriptions, looked at politely, and downloading what their rules choose (`FeedRuleStore`).
///
/// Each feed is looked at when it's due: after the person's own interval for it, or the usual one, but not sooner than the
/// feed asks; after errors, the breaks grow. It's only asked what changed, with `ETag` and `Last-Modified`. A few servers
/// are asked at once, and the feeds of one server one after another.
@Observable
@MainActor
final class FeedStore {
  private(set) var feeds: [Feed] = []
  private(set) var items: [UUID: [FeedItem]] = [:]
  private(set) var isRefreshing = false
  /// The feeds that are being looked at now.
  private(set) var refreshing: Set<UUID> = []
  /// For refreshes the person asked for. Scheduled ones note what went wrong in the feed's `problem`.
  var lastError: String?
  /// Set when the saved logins couldn't be opened, such as on another device.
  private(set) var loginProblem: String?
  /// The rules, what they downloaded, and the episodes of series.
  let rules: FeedRuleStore
  /// The paired server whose feeds this copy shows, or nil for this device's own (ServerMirror.swift).
  @ObservationIgnored weak var server: ServerMirror?
  /// Whether feeds and their rules may be changed from here: this device's always, a paired server's with the right to manage,
  /// which every change of them needs there. The screens offer no change that the server would refuse and take back.
  var canChange: Bool { server?.link.allows("feed.add") ?? true }
  /// Whether items may be marked read and feeds looked at again from here: a server's with the right to control.
  var canMark: Bool { server?.link.allows("feed.markRead") ?? true }
  /// Whether items may be downloaded from here: a server's with the right to add.
  var canDownload: Bool { server?.link.allows("feed.download") ?? true }

  @ObservationIgnored private let store: TorrentStore
  @ObservationIgnored private let storageURL: URL
  @ObservationIgnored private let vault: SecretFile<[String: FeedLogin]>
  @ObservationIgnored private var logins: [String: FeedLogin] = [:]
  @ObservationIgnored private var loading: Task<Void, Never>?
  @ObservationIgnored private var schedule: Task<Void, Never>?
  @ObservationIgnored private var sleeper: Task<Void, Never>?
  /// Items that are being added, which takes a moment, by "feed/item".
  @ObservationIgnored private var adding: Set<String> = []
  @ObservationIgnored private let logger = Logger(subsystem: "Swirl", category: "Feeds")

  /// How often a rule tries to add something, once with every look at its feed.
  private static let patience = 10
  static let itemsPerFeed = 300
  static let maximumFeeds = 1_000

  private struct Archive: Codable {
    /// 2 has the fields for being polite and logins; earlier ones are read the same way.
    var version: Int?
    var feeds: [Feed]
    var items: [UUID: [FeedItem]]
  }

  init(store: TorrentStore, storageURL: URL) {
    self.store = store
    self.storageURL = storageURL
    let folder = storageURL.deletingLastPathComponent()
    rules = FeedRuleStore(storageURL: folder.appending(path: "Feed Rules.json"))
    vault = SecretFile(url: folder.appending(path: "Feed Logins.vault"))
  }

  func start() {
    if let data = try? Data(contentsOf: storageURL) {
      if let archive = try? JSONDecoder().decode(Archive.self, from: data) {
        feeds = archive.feeds
        items = archive.items
      } else {
        SavedList.setAside(storageURL)
      }
    }
    rules.load()
    migrateFilters()
    loading = Task { await loadLogins() }
    schedule = Task { [weak self] in
      while !Task.isCancelled {
        let pause = await self?.tick() ?? FeedSchedule.usual
        // Nothing holds on to the store while it waits.
        guard let sleeper = self?.sleep(pause), !Task.isCancelled else { return }
        await sleeper.value
      }
    }
  }

  private func sleep(_ pause: TimeInterval) -> Task<Void, Never> {
    let sleeper = Task { _ = try? await Task.sleep(for: .seconds(pause)) }
    self.sleeper = sleeper
    return sleeper
  }

  /// Stops looking at feeds, for an engine that ends while the app goes on, as on Android.
  func shutdown() {
    schedule?.cancel()
    sleeper?.cancel()
    schedule = nil
  }

  /// Looks again at once, such as after a feed or a rule changed.
  private func wakeUp() { sleeper?.cancel() }

  /// What the paired server has, in the copy that shows it (ServerMirror.swift). This device's own store never gets it.
  func show(server feeds: [Feed], items: [UUID: [FeedItem]], isRefreshing: Bool) {
    self.feeds = feeds
    self.items = items
    self.isRefreshing = isRefreshing
    refreshing = isRefreshing ? Set(feeds.map(\.id)) : []
  }

  var unreadCount: Int { items.values.reduce(0) { $0 + $1.filter { !$0.isRead }.count } }
  func unreadCount(for id: UUID) -> Int { items[id]?.filter { !$0.isRead }.count ?? 0 }

  func items(for selection: UUID?) -> [FeedItem] {
    let list = selection.map { items[$0] ?? [] } ?? items.values.flatMap { $0 }
    return list.sorted { ($0.published ?? .distantPast) > ($1.published ?? .distantPast) }
  }

  func feed(_ id: UUID) -> Feed? { feeds.first { $0.id == id } }

  func item(_ feed: UUID, _ id: String) -> FeedItem? { items[feed]?.first { $0.id == id } }

  // MARK: Subscribing

  /// Subscribes and looks at the feed at once. "feed://" addresses are understood. `filter` makes a rule of its words.
  func addFeed(url: URL, filter: String) async {
    if let server { return await server.addFeed(url, filter: filter) }
    guard let address = OPML.address(url.absoluteString), let url = URL(string: address) else {
      lastError = FeedFailure.notWebAddress.localizedDescription
      return
    }
    guard !feeds.contains(where: { $0.url == url }) else { return }
    guard feeds.count < Self.maximumFeeds else {
      lastError = FeedFailure.tooManyFeeds.localizedDescription
      return
    }
    let feed = Feed(url: url, title: url.host ?? url.absoluteString, nextRefresh: .now, added: .now)
    feeds.append(feed)
    if !filter.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { updateFilter(feed.id, filter: filter) }
    save()
    await refresh([feed.id], isAsked: true)
  }

  func remove(_ id: UUID) {
    if let server { return server.removeFeed(id) }
    feeds.removeAll { $0.id == id }
    items[id] = nil
    rules.feedRemoved(id)
    if logins[id.uuidString] != nil {
      logins[id.uuidString] = nil
      Task { await saveLogins() }
    }
    save()
  }

  /// Changes the words the rule made from a feed's filter looks for, for the screens of earlier versions. Empty words
  /// remove that rule.
  func updateFilter(_ id: UUID, filter: String) {
    if let server { return server.setFeedFilter(id, filter) }
    guard let index = feeds.firstIndex(where: { $0.id == id }) else { return }
    let words = filter.trimmingCharacters(in: .whitespacesAndNewlines)
    feeds[index].autoDownloadFilter = words
    feeds[index].filterRule = rules.setFilter(words, for: feeds[index])
    save()
    wakeUp()
  }

  /// How often a feed is looked at, or nil for the usual. Between 5 minutes and a day.
  func setInterval(_ id: UUID, _ seconds: TimeInterval?) {
    if let server { return server.setFeedInterval(id, seconds) }
    guard let index = feeds.firstIndex(where: { $0.id == id }) else { return }
    feeds[index].interval = seconds.map { min(max($0, FeedSchedule.shortest), FeedSchedule.longest) }
    let feed = feeds[index]
    feeds[index].nextRefresh = FeedSchedule.next(
      after: feed.lastChecked ?? .now, interval: feed.refreshInterval, failures: feed.failures ?? 0, retryAfter: feed.retryAfter,
      skipHours: Set(feed.skipHours ?? []), skipDays: Set(feed.skipDays ?? []))
    save()
    wakeUp()
  }

  /// Every feed whose words were the old way of downloading automatically has a rule, once.
  private func migrateFilters() {
    var isChanged = false
    for index in feeds.indices {
      let words = feeds[index].autoDownloadFilter.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !words.isEmpty, feeds[index].filterRule.flatMap({ rules.rule($0) }) == nil else { continue }
      feeds[index].filterRule = rules.setFilter(words, for: feeds[index])
      isChanged = true
    }
    if isChanged { save() }
  }

  // MARK: Rules

  /// Saves a new or changed rule. With `applyingNow`, it also downloads what it fits among the items there are now, as the
  /// preview showed.
  @discardableResult
  func saveRule(_ rule: FeedRule, applyingNow: Bool = false) throws -> FeedRule {
    if let server { return try server.saveRule(rule, applyingNow: applyingNow) }
    var saved = try rules.save(rule)
    if let origin = saved.origin, let index = feeds.firstIndex(where: { $0.id == origin }) {
      // The screens of earlier versions show it as the feed's words while it's still only that.
      if case .containsAll(let words)? = saved.conditions.first, saved.conditions.count == 1, saved.feeds == [origin], saved.series == nil, saved.isEnabled {
        feeds[index].autoDownloadFilter = words
        feeds[index].filterRule = saved.id
      } else {
        feeds[index].autoDownloadFilter = ""
        feeds[index].filterRule = nil
        saved.origin = nil
        saved = try rules.save(saved)
      }
      save()
    }
    if applyingNow, saved.isEnabled {
      let candidates = feeds.filter { saved.reads($0.id) }.flatMap { items[$0.id] ?? [] }.filter { !$0.isDownloaded && $0.attempts == nil }.map(\.candidate)
      let id = saved.id
      Task {
        for download in await rules.decide(candidates, only: id) { start(download) }
      }
    }
    wakeUp()
    return saved
  }

  func removeRule(_ id: UUID) {
    if let server { return server.removeRule(id) }
    for index in feeds.indices where feeds[index].filterRule == id {
      feeds[index].filterRule = nil
      feeds[index].autoDownloadFilter = ""
    }
    rules.remove(id)
    save()
  }

  /// What a rule, saved or not, would do with every item of its feeds there is now, and why.
  func preview(_ rule: FeedRule) async -> [FeedPreviewEntry] {
    if let server { return await server.preview(rule) }
    let shown = feeds.filter { rule.reads($0.id) }
    let titles = Dictionary(shown.map { ($0.id, $0.title) }, uniquingKeysWith: { first, _ in first })
    let all = shown.flatMap { items[$0.id] ?? [] }
    let verdicts = await rules.preview(rule, all.map(\.candidate))
    let byKey = Dictionary(all.map { ("\($0.feedID)/\($0.id)", $0) }, uniquingKeysWith: { first, _ in first })
    return verdicts.compactMap { verdict in
      guard let item = byKey["\(verdict.feed)/\(verdict.item)"] else { return nil }
      return FeedPreviewEntry(item: item, feedTitle: titles[item.feedID] ?? "", verdict: verdict)
    }
    .sorted { ($0.published ?? .distantPast) > ($1.published ?? .distantPast) }
  }

  // MARK: Looking at feeds

  /// Looks at every feed now, as the person asked. Only a server that said when it may be asked again is left alone.
  func refreshAll() async {
    if let server { return await server.refreshFeeds(nil) }
    await refresh(feeds.map(\.id), isAsked: true)
  }

  func refresh(_ id: UUID) async {
    if let server { return await server.refreshFeeds(id) }
    await refresh([id], isAsked: true)
  }

  /// Looks at the feeds that are due, as the schedule does; for a moment in the background.
  func refreshDue() async {
    if let server { return await server.refreshDueFeeds() }
    _ = await tick()
  }

  /// What's due now: feeds, and episodes that waited long enough for a better quality. Says how long until the next.
  private func tick() async -> TimeInterval {
    await loading?.value
    let now = Date()
    let due = feeds.filter { ($0.nextRefresh ?? .distantPast) <= now }.map(\.id)
    if !due.isEmpty { await refresh(due, isAsked: false) }
    for download in await rules.expire() { start(download) }
    var next = feeds.compactMap(\.nextRefresh).min() ?? now.addingTimeInterval(FeedSchedule.usual)
    if let deadline = rules.nextDeadline { next = min(next, deadline) }
    return min(max(next.timeIntervalSince(Date()), 15), FeedSchedule.usual)
  }

  private struct Request: Sendable {
    var id: UUID
    var url: URL
    var headers: [String: String]
  }

  private struct Reply: Sendable {
    var id: UUID
    var date = Date()
    var answer: FeedAnswer?
    var document: FeedDocument?
    var failure: String?
  }

  private func refresh(_ ids: [UUID], isAsked: Bool) async {
    await loading?.value
    let wanted = ids.filter { refreshing.insert($0).inserted }
    guard !wanted.isEmpty else { return }
    isRefreshing = true
    var requests: [String: [Request]] = [:]
    for id in wanted {
      guard let request = request(for: id, isAsked: isAsked) else {
        refreshing.remove(id)
        continue
      }
      requests[request.url.host?.lowercased() ?? "", default: []].append(request)
    }
    // A few servers at once, and the feeds of one server one after another.
    await withTaskGroup(of: Void.self) { group in
      var running = 0
      for batch in requests.values {
        if running >= 4 {
          await group.next()
          running -= 1
        }
        group.addTask { [self] in
          for request in batch {
            guard !Task.isCancelled else { return }
            let result = await Self.fetch(request)
            await apply(result, isAsked: isAsked)
          }
        }
        running += 1
      }
    }
    refreshing.subtract(wanted)
    isRefreshing = !refreshing.isEmpty
    save()
  }

  /// What to ask a feed's server, or nil when it isn't asked now.
  private func request(for id: UUID, isAsked: Bool) -> Request? {
    guard let index = feeds.firstIndex(where: { $0.id == id }) else { return nil }
    let feed = feeds[index], now = Date()
    // A server that said when it may be asked again is left alone until then, also when the person asks.
    if let retryAfter = feed.retryAfter, retryAfter > now {
      if isAsked { lastError = String(localized: "Couldn’t refresh “\(feed.title)”: \(FeedFailure.asksToWait.localizedDescription)") }
      return nil
    }
    var headers = FeedValidators(etag: feed.etag, lastModified: feed.lastModified).requestHeaders
    headers["Accept"] = "application/rss+xml, application/atom+xml, application/xml;q=0.9, text/xml;q=0.9, */*;q=0.5"
    if feed.hasLogin == true {
      guard let login = logins[feed.id.uuidString] else {
        fail(index, FeedFailure.loginLocked.localizedDescription, isAsked: isAsked)
        return nil
      }
      guard FeedLogin.maySend(to: feed.url) else {
        fail(index, FeedFailure.loginNeedsHTTPS.localizedDescription, isAsked: isAsked)
        return nil
      }
      headers.merge(login.headers) { _, login in login }
    }
    return Request(id: id, url: feed.url, headers: headers)
  }

  private func fail(_ index: Int, _ message: String, isAsked: Bool) {
    feeds[index].problem = message
    feeds[index].lastChecked = .now
    feeds[index].failures = (feeds[index].failures ?? 0) + 1
    let feed = feeds[index]
    feeds[index].nextRefresh = FeedSchedule.next(after: .now, interval: feed.refreshInterval, failures: feed.failures ?? 1)
    if isAsked { lastError = String(localized: "Couldn’t refresh “\(feed.title)”: \(message)") }
  }

  /// Loads and reads a feed, away from the main thread.
  private nonisolated static func fetch(_ request: Request) async -> Reply {
    var urlRequest = URLRequest(url: request.url)
    for (name, value) in request.headers { urlRequest.setValue(value, forHTTPHeaderField: name) }
    do {
      let (data, response) = try await LimitedLoader.load(urlRequest, limit: LimitedLoader.feedLimit)
      let http = response as? HTTPURLResponse
      var headers: [String: String] = [:]
      for (name, value) in http?.allHeaderFields ?? [:] {
        if let name = name as? String, let value = value as? String { headers[name] = value }
      }
      let answer = FeedAnswer(status: http?.statusCode ?? 200, headers: headers)
      switch answer.kind {
      case .content: return Reply(id: request.id, answer: answer, document: try FeedDocument.parse(data))
      case .notModified: return Reply(id: request.id, answer: answer)
      case .failed(let failure): return Reply(id: request.id, answer: answer, failure: failure.localizedDescription)
      }
    } catch {
      return Reply(id: request.id, failure: error.localizedDescription)
    }
  }

  /// Notes what a look found, and hands what's new to the rules.
  private func apply(_ result: Reply, isAsked: Bool) async {
    guard let index = feeds.firstIndex(where: { $0.id == result.id }) else { return }
    var feed = feeds[index]
    feed.lastChecked = result.date
    if let failure = result.failure {
      feed.failures = (feed.failures ?? 0) + 1
      feed.problem = failure
      if isAsked { lastError = String(localized: "Couldn’t refresh “\(feed.title)”: \(failure)") }
      logger.error("A feed couldn't be read: \(failure, privacy: .private)")
    } else {
      feed.failures = nil
      feed.problem = nil
      feed.lastRefreshed = result.date
    }
    var asked = feed.askedInterval
    if let answer = result.answer {
      feed.retryAfter = answer.retryAfter
      if case .content = answer.kind {
        feed.etag = answer.validators.etag
        feed.lastModified = answer.validators.lastModified
      }
      if let maxAge = answer.maxAge { asked = max(asked ?? 0, maxAge) }
    }
    var newItems: [FeedItem] = []
    var listed: [FeedItem] = []
    if let document = result.document {
      if let title = document.title, !title.isEmpty { feed.title = title }
      if let page = document.homepage.flatMap(URL.init(string:)), ["http", "https"].contains(page.scheme?.lowercased()) { feed.homepage = page }
      let given = max(document.interval ?? 0, result.answer?.maxAge ?? 0)
      asked = given > 0 ? given : nil
      feed.skipHours = document.skipHours.isEmpty ? nil : document.skipHours.sorted()
      feed.skipDays = document.skipDays.isEmpty ? nil : document.skipDays.sorted()
      let merged = merge(document.entries, into: feed.id, at: result.date)
      newItems = merged.new
      listed = merged.listed
    }
    feed.askedInterval = asked
    feed.nextRefresh = FeedSchedule.next(
      after: result.date, interval: feed.refreshInterval, failures: feed.failures ?? 0, retryAfter: feed.retryAfter, skipHours: Set(feed.skipHours ?? []),
      skipDays: Set(feed.skipDays ?? []))
    // What the person changed meanwhile stays.
    let current = feeds[index]
    feed.interval = current.interval
    feed.autoDownloadFilter = current.autoDownloadFilter
    feed.filterRule = current.filterRule
    feed.hasLogin = current.hasLogin
    feeds[index] = feed
    guard result.failure == nil else { return }
    let retries = (items[feed.id] ?? []).filter { $0.attempts != nil && !newItems.contains($0) }
    // What the rules turned down only for what the feed can still change, such as too few seeds, is judged again while the
    // feed lists it. What a rule took is never among it.
    let again = listed.filter { $0.attempts == nil && rules.ledger.isUndecided($0.candidate) }
    if !newItems.isEmpty || !again.isEmpty {
      for download in await rules.decide(newItems.map(\.candidate), again: again.map(\.candidate)) { start(download) }
    }
    for item in retries { retry(item) }
  }

  /// Adds what's new, and keeps the newest of all. Returns what's new, and what the feed still lists of what it had.
  private func merge(_ entries: [FeedEntry], into id: UUID, at date: Date) -> (new: [FeedItem], listed: [FeedItem]) {
    var existing = Dictionary((items[id] ?? []).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    var new: [FeedItem] = []
    var listed: [String] = []
    for entry in entries {
      let key = entry.guid ?? entry.torrentURL ?? entry.title
      if var known = existing[key] {
        // How many share it changes, and a size it didn't give may come later; the rest is as it was first seen.
        known.seeds = entry.seeds ?? known.seeds
        known.peers = entry.peers ?? known.peers
        known.size = known.size ?? entry.size
        existing[key] = known
        listed.append(key)
        continue
      }
      let item = FeedItem(
        id: key, feedID: id, title: entry.title, link: entry.link.flatMap(URL.init(string:)), torrentURL: entry.torrentURL, published: entry.published,
        size: entry.size, magnetURI: entry.magnetURI, infoHash: entry.infoHash, seeds: entry.seeds, peers: entry.peers,
        categories: entry.categories.isEmpty ? nil : entry.categories, firstSeen: date)
      existing[key] = item
      new.append(item)
    }
    let kept = existing.values.sorted { ($0.published ?? $0.firstSeen ?? .distantPast) > ($1.published ?? $1.firstSeen ?? .distantPast) }.prefix(Self.itemsPerFeed)
    items[id] = Array(kept)
    let byID = Dictionary(kept.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    return (new.filter { byID[$0.id] != nil }, listed.compactMap { byID[$0] })
  }

  // MARK: Downloading

  /// Adds an item the person chose. A rule's items are added with `start`.
  func download(_ item: FeedItem) {
    if let server { return server.downloadFeedItem(item) }
    let key = "\(item.feedID)/\(item.id)"
    guard let target = item.torrentURL ?? item.magnetURI ?? item.link?.absoluteString, !adding.contains(key) else { return }
    adding.insert(key)
    mark(item, read: true)
    let headers = loginHeaders(for: URL(string: target), feed: item.feedID)
    Task {
      defer { adding.remove(key) }
      var isThere = false
      if target.lowercased().hasPrefix("magnet:") {
        isThere = await store.addMagnet(target, options: AddTorrentOptions())?.value ?? false
      } else if let url = URL(string: target), ["http", "https"].contains(url.scheme?.lowercased()) {
        if headers.isEmpty {
          isThere = await store.downloadTorrent(from: url)
        } else {
          do {
            isThere = try await store.enqueue(data: try await Self.torrentFile(at: url, headers: headers), sourceName: url.lastPathComponent)?.value ?? true
          } catch is TorrentStore.IsMedia {
            store.downloadMedia(from: url.absoluteString)
          } catch {
            store.presentedError = PresentedError(title: String(localized: "Couldn’t Download the Torrent"), message: error.localizedDescription)
          }
        }
      }
      if isThere { downloadedByHand(item, as: nil) }
    }
  }

  /// The torrent file an item links to, with its feed's login when it's on the same site. Throws `TorrentStore.IsMedia`
  /// for a page or a film.
  func torrentFile(for item: FeedItem) async throws -> Data {
    guard let target = item.torrentURL ?? item.link?.absoluteString, let url = URL(string: target), ["http", "https"].contains(url.scheme?.lowercased())
    else { throw URLError(.badURL) }
    return try await Self.torrentFile(at: url, headers: loginHeaders(for: url, feed: item.feedID))
  }

  /// Notes that the person added an item: in the history, and for the series rules that fit it, which then don't take
  /// another release of its episode.
  func downloadedByHand(_ item: FeedItem, as id: TorrentID?) {
    mark(item, read: true, downloaded: true)
    rules.downloadedByHand(item.candidate, torrent: id, feedTitle: feed(item.feedID)?.title ?? "")
  }

  private nonisolated static func torrentFile(at url: URL, headers: [String: String]) async throws -> Data {
    var request = URLRequest(url: url)
    for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
    return try await LimitedLoader.load(request, limit: LimitedLoader.torrentLimit) { response in
      if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) { throw URLError(.badServerResponse) }
      let type = response.mimeType?.lowercased() ?? ""
      if type == "text/html" || type.hasPrefix("video/") || type.hasPrefix("audio/") { throw TorrentStore.IsMedia() }
    }.0
  }

  /// A feed's login goes along to its own site only (`FeedLogin.belongs`).
  private func loginHeaders(for url: URL?, feed id: UUID) -> [String: String] {
    guard let url, let feed = self.feed(id), feed.hasLogin == true, let login = logins[id.uuidString], FeedLogin.belongs(url, toFeedAt: feed.url) else { return [:] }
    return login.headers
  }

  /// Adds what a rule chose, with the rule's place, category, priority and limits. Never asks anything.
  private func start(_ download: FeedDownload) {
    let candidate = download.candidate
    let key = "\(candidate.feed)/\(candidate.item)"
    guard !adding.contains(key) else { return }
    guard let rule = rules.rule(download.rule) else {
      rules.failed(download, message: nil, feedTitle: "")
      return
    }
    adding.insert(key)
    let attempt = noteAttempt(download)
    let options = makeOptions(for: rule.action, feed: candidate.feed)
    let headers = loginHeaders(for: (candidate.torrentURL ?? candidate.link).flatMap(URL.init(string:)), feed: candidate.feed)
    let session = store.session
    Task {
      let outcome = await Self.add(candidate, options: options, headers: headers, action: rule.action, session: session)
      adding.remove(key)
      finish(download, attempt: attempt, outcome: outcome)
    }
  }

  /// Tries again what a rule chose but couldn't add yet. What an earlier version's filter chose belongs to its rule now.
  private func retry(_ item: FeedItem) {
    guard let id = item.pickedBy ?? feed(item.feedID)?.filterRule, rules.rule(id) != nil else {
      note(item) {
        $0.attempts = nil
        $0.pickedBy = nil
        $0.episodeKeys = nil
      }
      return
    }
    start(FeedDownload(candidate: item.candidate, rule: id, keys: item.episodeKeys ?? [], episode: nil, isCorrection: false))
  }

  private func makeOptions(for action: FeedAction, feed: UUID) -> AddTorrentOptions {
    var options = AddTorrentOptions()
    switch action.place {
    case .folder(let path)?:
      options.save(to: .folder(URL(filePath: path, directoryHint: .isDirectory)))
      options.placeIsChosen = true
    case .cloud(let account, let path)?:
      options.save(to: .cloud(CloudLocation(account: account, path: path)))
      options.placeIsChosen = true
    case nil:
      // The category's place, if it has one, or the usual one.
      options.save(to: store.settings.downloadLocation)
    }
    options.startPaused = action.startsPaused
    options.priority = action.priority ?? .normal
    options.labels = action.labels
    options.category = action.category.map(CategoryChoice.category) ?? .automatic
    options.source = .feed(feed.uuidString)
    return options
  }

  private enum Outcome: Sendable {
    case added(TorrentID)
    case alreadyThere
    /// `isLasting` when trying again won't help.
    case failed(String, isLasting: Bool)
  }

  private nonisolated static func add(
    _ candidate: FeedCandidate, options: AddTorrentOptions, headers: [String: String], action: FeedAction, session: TorrentSession
  ) async -> Outcome {
    func isMagnet(_ text: String) -> Bool { text.lowercased().hasPrefix("magnet:") }
    do {
      var id: TorrentID?
      var failure: (any Error)?
      if let target = candidate.torrentURL ?? candidate.link, !isMagnet(target) {
        if let url = URL(string: target), ["http", "https"].contains(url.scheme?.lowercased()) {
          do {
            id = try await session.add(torrentFile: try await torrentFile(at: url, headers: headers), options: options)
          } catch SessionError.duplicate {
            return .alreadyThere
          } catch {
            failure = error
          }
        }
      }
      // A magnet link of the same item is the other way to it.
      if id == nil, let magnet = [candidate.torrentURL, candidate.magnetURI].compactMap({ $0 }).first(where: isMagnet) {
        id = try await session.add(magnet: magnet, options: options)
      }
      guard let id else {
        if failure is TorrentStore.IsMedia { return .failed(FeedFailure.notATorrent.localizedDescription, isLasting: true) }
        return .failed(failure?.localizedDescription ?? FeedFailure.nothingToDownload.localizedDescription, isLasting: failure == nil)
      }
      if action.downloadLimit != nil || action.uploadLimit != nil { await session.setLimits(id, download: action.downloadLimit, upload: action.uploadLimit) }
      return .added(id)
    } catch SessionError.duplicate {
      return .alreadyThere
    } catch {
      return .failed(error.localizedDescription, isLasting: false)
    }
  }

  /// Marks the item as being tried, so that the next look tries again if this doesn't work. Returns the how-manieth try it is.
  private func noteAttempt(_ download: FeedDownload) -> Int {
    guard let item = self.item(download.candidate.feed, download.candidate.item) else { return Self.patience }
    let attempt = (item.attempts ?? 0) + 1
    note(item) {
      $0.isRead = true
      $0.attempts = attempt
      $0.pickedBy = download.rule
      $0.episodeKeys = download.keys.isEmpty ? nil : download.keys
    }
    return attempt
  }

  private func finish(_ download: FeedDownload, attempt: Int, outcome: Outcome) {
    let feedTitle = feed(download.candidate.feed)?.title ?? ""
    let item = self.item(download.candidate.feed, download.candidate.item)
    func settle(_ change: (inout FeedItem) -> Void) {
      guard let item else { return }
      note(item) {
        change(&$0)
        $0.attempts = nil
        $0.pickedBy = nil
        $0.episodeKeys = nil
      }
    }
    switch outcome {
    case .added(let id):
      settle {
        $0.isDownloaded = true
        $0.problem = nil
      }
      rules.added(download, torrent: id, isNew: true, feedTitle: feedTitle)
    case .alreadyThere:
      settle {
        $0.isDownloaded = true
        $0.problem = nil
      }
      rules.added(download, torrent: nil, isNew: false, feedTitle: feedTitle)
    case .failed(let message, let isLasting):
      if isLasting || attempt >= Self.patience {
        settle { $0.problem = message }
        rules.failed(download, message: message, feedTitle: feedTitle)
        store.presentedError = PresentedError(title: String(localized: "Couldn’t Download the Torrent"), message: "\(download.candidate.title): \(message)")
      } else if let item {
        // Tried again with the next look at its feed.
        note(item) { $0.problem = message }
      }
    }
  }

  private func note(_ item: FeedItem, _ change: (inout FeedItem) -> Void) {
    guard let index = items[item.feedID]?.firstIndex(where: { $0.id == item.id }) else { return }
    change(&items[item.feedID]![index])
    save()
  }

  func mark(_ item: FeedItem, read: Bool, downloaded: Bool? = nil) {
    if let server { return server.markFeedItem(item, read: read) }
    guard var list = items[item.feedID], let index = list.firstIndex(where: { $0.id == item.id }) else { return }
    list[index].isRead = read
    if let downloaded { list[index].isDownloaded = downloaded }
    items[item.feedID] = list
    save()
  }

  func markAllRead(_ feedID: UUID?) {
    if let server { return server.markAllFeedItemsRead(feedID) }
    for id in feedID.map({ [$0] }) ?? Array(items.keys) {
      items[id] = items[id]?.map { item in
        var item = item
        item.isRead = true
        return item
      }
    }
    save()
  }

  // MARK: Logins

  /// Keeps a feed's login in the encrypted store, and looks at the feed with it at once. A password or cookie that's left
  /// empty stays what it was, because they're never shown again.
  func setLogin(_ id: UUID, username: String, password: String, cookie: String) async throws {
    if let server { return try await server.setFeedLogin(id, username: username, password: password, cookie: cookie) }
    await loading?.value
    guard feed(id) != nil else { return }
    let typed = try FeedLogin.checked(username: username, password: password, cookie: cookie)
    let old = logins[id.uuidString] ?? FeedLogin()
    let login = FeedLogin(username: typed.username, password: typed.password.isEmpty ? old.password : typed.password, cookie: typed.cookie.isEmpty ? old.cookie : typed.cookie)
    var all = logins
    all[id.uuidString] = login.isEmpty ? nil : login
    try await save(all)
    loginChanged(id, hasLogin: !login.isEmpty)
  }

  /// The user name of a feed's saved login, for its page. Passwords and cookies are never shown again.
  func savedLoginName(for id: UUID) -> String? { logins[id.uuidString].flatMap { $0.username.isEmpty ? nil : $0.username } }

  func removeLogin(_ id: UUID) async throws {
    if let server { return try await server.removeFeedLogin(id) }
    await loading?.value
    var all = logins
    all[id.uuidString] = nil
    try await save(all)
    loginChanged(id, hasLogin: false)
  }

  private func loginChanged(_ id: UUID, hasLogin: Bool) {
    guard let index = feeds.firstIndex(where: { $0.id == id }) else { return }
    feeds[index].hasLogin = hasLogin ? true : nil
    // Another login can see other things, so all of it is asked for again, at once.
    feeds[index].etag = nil
    feeds[index].lastModified = nil
    feeds[index].failures = nil
    feeds[index].problem = nil
    feeds[index].nextRefresh = .now
    save()
    wakeUp()
  }

  private func loadLogins() async {
    let result = await Task.detached { [vault] in Swift.Result { try vault.load() ?? [:] } }.value
    switch result {
    case .success(let saved):
      logins = saved
      loginProblem = nil
    case .failure(let error):
      loginProblem = error.localizedDescription
      logger.error("Couldn't open the feeds' logins: \(error.kindForLog, privacy: .public) \(String(describing: error), privacy: .private)")
    }
  }

  private func save(_ all: [String: FeedLogin]) async throws {
    // Logins that can't be opened any more aren't worth keeping.
    if loginProblem != nil { vault.setAside() }
    try await Task.detached { [vault] in if all.isEmpty { try vault.delete() } else { try vault.save(all) } }.value
    logins = all
    loginProblem = nil
  }

  private func saveLogins() async {
    do { try await save(logins) } catch {
      logger.error("Couldn't save the feeds' logins: \(error.kindForLog, privacy: .public) \(String(describing: error), privacy: .private)")
    }
  }

  // MARK: Moving in and out

  /// Every feed as OPML, which other feed readers read. Logins aren't in it.
  func exportOPML() -> Data {
    OPML.write(feeds.map { OPML.Feed(title: $0.title, url: $0.url.absoluteString, homepage: $0.homepage?.absoluteString) }, title: OPML.defaultTitle)
  }

  /// Subscribes to the feeds of an OPML file that aren't there yet. They're looked at one after another over the next minutes.
  func importOPML(_ data: Data) throws -> FeedImport {
    if let server { return try server.importFeeds(data) }
    let found = try OPML.parse(data)
    var result = FeedImport()
    for entry in found {
      guard feeds.count < Self.maximumFeeds, let url = URL(string: entry.url), !feeds.contains(where: { $0.url == url }) else {
        result.skipped += 1
        continue
      }
      feeds.append(Feed(url: url, title: entry.title, homepage: entry.homepage.flatMap(URL.init(string:)), nextRefresh: .now.addingTimeInterval(Double(result.feeds) * 10), added: .now))
      result.feeds += 1
    }
    save()
    wakeUp()
    return result
  }

  /// Rules as a file that another device can import, with the addresses of their feeds.
  func exportRules(_ ids: [UUID]? = nil) -> Data {
    let chosen = rules.rules.filter { ids?.contains($0.id) ?? true }
    let addresses = Dictionary(feeds.map { ($0.id, $0.url.absoluteString) }, uniquingKeysWith: { first, _ in first })
    return FeedRuleFile(rules: chosen.map { rule in FeedRuleFile.Entry(rule: rule, feeds: rule.feeds.compactMap { addresses[$0] }) }).data()
  }

  /// Adds the rules of a file: Swirl's own, or qBittorrent's. Feeds they read that aren't there yet are subscribed to,
  /// categories are found by their names, and folders only kept where they're on this device.
  func importRules(_ data: Data) throws -> FeedImport {
    // A file of rules can name any folder there, so servers don't take one from afar.
    if server != nil { throw ServerLinkError.notFromAfar }
    let found = try FeedRuleFile.read(data)
    var result = FeedImport()
    for imported in found {
      var rule = imported.rule
      rule.id = UUID()
      rule.origin = nil
      rule.created = .now
      var ids: [UUID] = []
      for address in imported.feeds {
        guard let normalized = OPML.address(address), let url = URL(string: normalized) else { continue }
        if let existing = feeds.first(where: { $0.url == url }) {
          ids.append(existing.id)
        } else if feeds.count < Self.maximumFeeds {
          let feed = Feed(url: url, title: url.host ?? normalized, nextRefresh: .now.addingTimeInterval(Double(result.feeds) * 10), added: .now)
          feeds.append(feed)
          ids.append(feed.id)
          result.feeds += 1
        }
      }
      // A rule for feeds that aren't there would read every feed instead.
      if !imported.feeds.isEmpty, ids.isEmpty {
        result.skipped += 1
        continue
      }
      rule.feeds = ids
      if let name = imported.categoryName {
        if let category = store.categories.category(named: name) {
          rule.action.category = category.id
        } else if !rule.action.labels.contains(name) {
          rule.action.labels.append(name)
        }
      }
      if let folder = imported.folder, FileManager.default.fileExists(atPath: folder) { rule.action.place = .folder(folder) }
      // A folder or connection that's on another device isn't here.
      if case .folder(let path)? = rule.action.place, !FileManager.default.fileExists(atPath: path) { rule.action.place = nil }
      if case .cloud? = rule.action.place, store.cloud?.account(rule.action.place.flatMap(Self.account)) == nil { rule.action.place = nil }
      if let category = rule.action.category, store.categories.category(category) == nil { rule.action.category = nil }
      do {
        try rules.save(rule)
        result.rules += 1
      } catch {
        result.skipped += 1
      }
    }
    save()
    wakeUp()
    return result
  }

  private static func account(_ place: FeedPlace) -> UUID? { if case .cloud(let account, _) = place { account } else { nil } }

  #if DEBUG
  /// Sample data for interface review. Nothing is saved.
  func showSamples() {
    let linux = Feed(url: URL(string: "https://example.org/linux.xml")!, title: "Linux Releases", autoDownloadFilter: "ubuntu lts")
    let films = Feed(url: URL(string: "https://example.org/films.xml")!, title: "Open Movies")
    func item(_ feed: Feed, _ title: String, hours: Double, size: Int64, isRead: Bool = false, isDownloaded: Bool = false) -> FeedItem {
      FeedItem(
        id: title, feedID: feed.id, title: title, link: URL(string: "https://example.org"), torrentURL: "https://example.org/a.torrent",
        published: .now.addingTimeInterval(-hours * 3_600), size: size, isRead: isRead, isDownloaded: isDownloaded, seeds: Int(size / 50_000_000))
    }
    feeds = [linux, films]
    items = [
      linux.id: [
        item(linux, "Ubuntu 26.04.1 LTS Desktop (arm64)", hours: 2, size: 6_420_000_000, isDownloaded: true),
        item(linux, "Fedora Workstation 44 Live", hours: 20, size: 2_340_000_000, isDownloaded: true),
        item(linux, "Debian 13.3 netinst", hours: 70, size: 784_000_000, isRead: true),
      ],
      films.id: [
        item(films, "Sprite Fright (2021) 2160p", hours: 5, size: 3_120_000_000),
        item(films, "Spring (2019) 1080p", hours: 96, size: 890_000_000, isRead: true),
      ],
    ]
    rules.showSamples(linux: linux, films: films)
  }
  #endif

  private func save() {
    SavedList.save(Archive(version: 2, feeds: feeds, items: items), to: storageURL)
  }
}
