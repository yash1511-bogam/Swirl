#if canImport(AppKit)
import AppKit
#else
import UIKit
#endif
import Foundation
import MediaKit
import Observation
import RemoteKit
import RemoteModel
import TorrentEngine

/// Built-in transfer filters shown in the sidebar.
enum TransferFilter: String, CaseIterable, Identifiable, Hashable, Codable {
  case all, downloading, seeding, completed, active, paused, queued, checking, errors

  var id: String { rawValue }

  var title: String {
    switch self {
    case .all: String(localized: "All Transfers")
    case .downloading: String(localized: "Downloading")
    case .seeding: String(localized: "Seeding")
    case .completed: String(localized: "Completed")
    case .active: String(localized: "Active")
    case .paused: String(localized: "Paused")
    case .queued: String(localized: "Queued")
    case .checking: String(localized: "Checking")
    case .errors: String(localized: "Errors")
    }
  }

  var systemImage: String {
    switch self {
    case .all: "tray.full"
    case .downloading: "arrow.down.circle"
    case .seeding: "arrow.up.circle"
    case .completed: "checkmark.circle"
    case .active: "bolt"
    case .paused: "pause.circle"
    case .queued: "clock"
    case .checking: "arrow.clockwise.circle"
    case .errors: "exclamationmark.triangle"
    }
  }

  func matches(_ t: TorrentSnapshot) -> Bool {
    switch self {
    case .all: true
    case .downloading: t.activity == .downloading || t.activity == .fetchingMetadata
    case .seeding: t.activity == .seeding
    case .completed: t.isComplete
    case .active: t.downloadRate >= 1 || t.uploadRate >= 1 || t.activity == .checking || t.activity == .fetchingMetadata
    case .paused: t.activity == .paused || t.activity == .stopped
    case .queued: t.activity.isQueued
    case .checking: t.activity == .checking
    case .errors: t.activity == .error
    }
  }
}

enum SidebarItem: Hashable, Codable {
  case filter(TransferFilter)
  case label(String)
  /// A category, by its ID.
  case category(String)
  case tracker(String)
  case feeds
  case feed(UUID)
  /// Videos and audio from web pages.
  case media
  /// Every cloud connection, or the files in one.
  case cloud
  case cloudAccount(UUID)

  var isTransferList: Bool {
    switch self {
    case .feeds, .feed, .media, .cloud, .cloudAccount: false
    default: true
    }
  }
}

struct PresentedError: Identifiable {
  let id = UUID()
  var title: String
  var message: String
}

/// A torrent file waiting for the user to confirm its options.
struct PendingTorrent: Identifiable {
  let id = UUID()
  var data: Data
  var metainfo: Metainfo
  var sourceName: String
  /// The paired server it's added on, by its ID, or nil for this device: see TorrentStore+Remote.swift.
  var server: String?
}

struct RemovalRequest: Identifiable {
  let id = UUID()
  var ids: [TorrentID]
  var deleteData: Bool
  var names: [String]
}

/// What a sheet for categories is for.
enum CategorySheet: Identifiable {
  /// Puts these transfers into a category.
  case assign([TorrentID])
  /// Changes several things of these transfers at once.
  case change([TorrentID])
  /// Edits a category, by its ID.
  case edit(String)

  var id: String {
    switch self {
    case .assign(let ids): "assign:" + ids.map(\.rawValue).joined(separator: ",")
    case .change(let ids): "change:" + ids.map(\.rawValue).joined(separator: ",")
    case .edit(let id): "edit:" + id
    }
  }
}

extension TorrentSnapshot {
  var canResume: Bool { activity == .paused || activity == .stopped || activity == .error }
  var canPause: Bool { !canResume }
}

/// The app's view of the engine: snapshots, selection, filters and user actions.
@Observable
@MainActor
final class TorrentStore {
  @ObservationIgnored let session: TorrentSession
  @ObservationIgnored let settings: AppSettings
  @ObservationIgnored var onUpdate: ((SessionUpdate) -> Void)?
  @ObservationIgnored var onCompletion: ((TorrentID, String) -> Void)?
  @ObservationIgnored var onFailure: ((TorrentID, String, String) -> Void)?
  /// Web downloads, which Pause All, Resume All and the combined speed include.
  @ObservationIgnored weak var media: MediaStore?
  /// Ordinary web downloads, the third kind of transfer: see WebDownloadStore.swift.
  @ObservationIgnored weak var web: WebDownloadStore?
  @ObservationIgnored weak var cloud: CloudStore?
  @ObservationIgnored weak var uploads: CloudUploads?
  /// This device's folders kept in step with the cloud, whose runs count as work (WorkMonitor.swift).
  @ObservationIgnored weak var sync: CloudSync?
  /// Categories, their rules, batches and what happens after finishing: see Categories.swift.
  @ObservationIgnored let categories: CategoryStore
  /// Media that waits with the transfers, and what it moves over mobile data: see TorrentStore+Queue.swift.
  @ObservationIgnored let conditions = ConditionFollower()
  /// Paired Swirl servers, one of which can be shown instead of this device, with every action going there: see
  /// RemoteServers.swift and TorrentStore+Remote.swift.
  var servers: RemoteServers?
  /// This device's own last update, shown again when it's chosen after a server. It's observed, because what's about this
  /// device, such as keeping it awake, follows it also while a server's transfers are shown.
  private(set) var localUpdate: SessionUpdate?
  /// What holds back every transfer of this device, also while a server's are shown. It only changes when the reason does, so
  /// that what follows it, such as web downloads, isn't woken by every update.
  private(set) var deviceWaitReason: WaitReason?
  @ObservationIgnored private var updatesTask: Task<Void, Never>?
  @ObservationIgnored private var eventsTask: Task<Void, Never>?

  private(set) var torrents: [TorrentSnapshot] = []
  private(set) var statistics = SessionStatistics()
  private(set) var filterCounts: [TransferFilter: Int] = [:]
  private(set) var labels: [(name: String, count: Int)] = []
  private(set) var trackers: [(host: String, count: Int)] = []
  private(set) var hasLoaded = false

  var sidebarSelection: SidebarItem? = .filter(.all)
  var selection: Set<TorrentID> = []
  var searchText = ""
  var presentedError: PresentedError?
  var pendingTorrents: [PendingTorrent] = []
  var isImportingTorrentFile = false
  var isAddingMagnet = false
  var magnetDraft = ""
  /// Magnet links the person sent to the cloud, until their metadata says how large their pieces are (TorrentStore+TemporarySpace.swift).
  @ObservationIgnored var linksSayingSpace: Set<TorrentID> = []
  var isCreatingTorrent = false
  var isAddingFeed = false
  /// Incremented to bring Video & Audio's link field into focus.
  var mediaRequest = 0
  /// A link for it to look up right away.
  var mediaDraft = ""
  /// Links for it to find out about first: files, pages, torrents, video or audio (`downloadLinks`).
  var linksDraft = ""
  var removalRequest: RemovalRequest?
  var labelEditorTarget: [TorrentID]?
  /// A sheet for categories: putting transfers into one, changing many at once, or editing one.
  var categorySheet: CategorySheet?
  #if !os(macOS)
  /// The transfers whose files are about to move, while the person picks a folder.
  var moveTarget: [TorrentID]?
  /// The transfer that's being given another name.
  var renameTarget: TorrentSnapshot?
  #endif
  /// Incremented to move keyboard focus to the search field (⌘F).
  var searchFocusRequest = 0

  init(session: TorrentSession, settings: AppSettings) {
    self.session = session
    self.settings = settings
    categories = CategoryStore(session: session, settings: settings)
    SavedList.onFailure = { [weak self] error in
      self?.presentedError = PresentedError(title: String(localized: "Something Went Wrong"), message: error.localizedDescription)
    }
  }

  func start() {
    let session = self.session
    if let cloud {
      session.setDestinations(cloud.torrentDestinations)
      session.setKeySealing(CloudStore.keySealing)
      // Uploads, copies, folders kept in step and videos share the transfers' limit for the cloud.
      cloud.shareUploadLimit(of: session)
    }
    updatesTask = Task { [weak self] in
      // Transfers on their way to the cloud need its keys.
      await self?.cloud?.load()
      await session.start()
      if let self {
        self.categories.start(store: self)
        self.conditions.start(self)
      }
      for await update in await session.updates() {
        self?.apply(update)
      }
    }
    eventsTask = Task { [weak self] in
      for await event in session.events {
        self?.handle(event)
      }
    }
  }

  /// Sample data shown instead of live transfers (Debug builds only).
  @ObservationIgnored private(set) var isShowingSamples = false

  #if DEBUG
  func showSamples(_ torrents: [TorrentSnapshot] = TorrentSnapshot.samples) {
    isShowingSamples = true
    var stats = SessionStatistics()
    stats.downloadRate = 24_700_000
    stats.uploadRate = 4_070_000
    stats.sessionDownloaded = 38_400_000_000
    stats.sessionUploaded = 9_800_000_000
    stats.isListening = true
    stats.listenPort = 51413
    stats.dhtNodes = 312
    apply(SessionUpdate(torrents: torrents, statistics: stats), fromSamples: true)
  }
  #endif

  /// Full details for the inspector.
  func details(for id: TorrentID) async -> TorrentDetails? {
    if isShowingSamples, let sample = torrents.first(where: { $0.id == id }) { return .sample(for: sample) }
    if let remote { return await remote.details(for: id) }
    return await session.details(for: id)
  }

  private func apply(_ update: SessionUpdate, fromSamples: Bool = false) {
    if isShowingSamples, !fromSamples { return }
    if !fromSamples {
      localUpdate = update
      if deviceWaitReason != update.statistics.waiting { deviceWaitReason = update.statistics.waiting }
    }
    // While a paired server is shown, this device's transfers go on without being shown.
    if remote == nil { show(update.torrents, update.statistics) }
    categories.updated(update)
    if !fromSamples { conditions.follow(update.statistics.waiting, self) }
    onUpdate?(update)
  }

  /// Shows these transfers in every list and count: this device's, or a paired server's.
  func show(_ shown: [TorrentSnapshot], _ shownStatistics: SessionStatistics) {
    torrents = shown
    statistics = shownStatistics
    hasLoaded = true
    var counts: [TransferFilter: Int] = [:]
    for filter in TransferFilter.allCases { counts[filter] = shown.filter(filter.matches).count }
    filterCounts = counts
    var labelCounts: [String: Int] = [:]
    var trackerCounts: [String: Int] = [:]
    for torrent in shown {
      for label in torrent.labels { labelCounts[label, default: 0] += 1 }
      for host in torrent.trackerHosts { trackerCounts[host, default: 0] += 1 }
    }
    labels = labelCounts.sorted { $0.key.localizedStandardCompare($1.key) == .orderedAscending }.map { ($0.key, $0.value) }
    trackers = trackerCounts.sorted { $0.value > $1.value }.map { ($0.key, $0.value) }
    let existing = Set(shown.map(\.id))
    if !selection.isSubset(of: existing) { selection = selection.intersection(existing) }
  }

  private func handle(_ event: SessionEvent) {
    switch event {
    case .completed(let id, let name): onCompletion?(id, name)
    case .failed(let id, let name, let message): onFailure?(id, name, message)
    case .added(let id): selection = [id]
    case .networkRestored:
      media?.networkRestored()
      web?.networkRestored()
      uploads?.networkRestored()
    case .networkMoved:
      // What went over the network before may hang until it times out: it starts again at once instead.
      media?.networkRestored()
      web?.networkRestored()
      uploads?.networkMoved()
    case .libraryFailed(let message):
      presentedError = PresentedError(title: String(localized: "Something Went Wrong"), message: message)
    case .metadataReceived(let id, let name): metadataArrived(id, name: name)
    case .removed(let id): linksSayingSpace.remove(id)
    }
  }

  // MARK: Derived data

  var visibleTorrents: [TorrentSnapshot] {
    let query = searchText.trimmingCharacters(in: .whitespaces)
    return torrents.filter { torrent in
      let inSection: Bool =
        switch sidebarSelection ?? .filter(.all) {
        case .filter(let filter): filter.matches(torrent)
        case .label(let label): torrent.labels.contains(label)
        case .category(let id): torrent.category == id
        case .tracker(let host): torrent.trackerHosts.contains(host)
        case .feeds, .feed, .media, .cloud, .cloudAccount: true
        }
      guard inSection else { return false }
      guard !query.isEmpty else { return true }
      return torrent.name.localizedStandardContains(query) || torrent.labels.contains { $0.localizedStandardContains(query) }
        || torrent.id.rawValue.hasPrefix(query.lowercased())
    }
  }

  var selectedTorrents: [TorrentSnapshot] { torrents.filter { selection.contains($0.id) } }

  var singleSelection: TorrentSnapshot? {
    guard selection.count == 1, let id = selection.first else { return nil }
    return torrents.first { $0.id == id }
  }

  var sectionTitle: String {
    switch sidebarSelection ?? .filter(.all) {
    case .filter(let filter): filter.title
    case .label(let label): label
    case .category(let id): categories.category(id)?.name ?? String(localized: "Category")
    case .tracker(let host): host
    case .feeds: String(localized: "Feeds")
    case .feed: String(localized: "Feed")
    case .media: String(localized: "Downloads")
    case .cloud: String(localized: "Cloud Storage")
    case .cloudAccount(let id): cloud?.account(id)?.name ?? String(localized: "Cloud Storage")
    }
  }

  // While a server is shown, its torrents are, but `media` and `web` stay this device's: they don't count with the server's.
  var canResumeAny: Bool { torrents.contains(where: \.canResume) || (remote == nil && (media?.canResumeAny == true || web?.canResumeAny == true)) }
  var canPauseAny: Bool { torrents.contains(where: \.canPause) || (remote == nil && (media?.canPauseAny == true || web?.canPauseAny == true)) }

  /// Torrents and web downloads together.
  var downloadRate: Double { statistics.downloadRate + (remote == nil ? (media?.downloadRate ?? 0) + (web?.downloadRate ?? 0) : 0) }

  var activeCount: Int { filterCounts[.active] ?? 0 }
  var completedCount: Int { filterCounts[.completed] ?? 0 }

  /// Combined progress of everything downloading, for the Dock and menu bar.
  var overallDownloadProgress: Double? {
    let downloading = torrents.filter { $0.activity == .downloading && $0.hasMetadata }
    let wanted = downloading.reduce(Int64(0)) { $0 + $1.wantedSize }
    guard wanted > 0 else { return nil }
    return Double(downloading.reduce(Int64(0)) { $0 + $1.completedSize }) / Double(wanted)
  }

  // MARK: Adding

  func open(_ urls: [URL]) {
    let media = urls.filter { $0.isFileURL && SharedMedia.isMedia($0.lastPathComponent) }
    if !media.isEmpty { share(media) }
    for url in urls where !media.contains(url) {
      if let scheme = url.scheme?.lowercased(), scheme == "swirl" || scheme == "swifttorrent" {
        // A server's QR code opens Swirl with its pairing link: RemoteServers.swift. Deep links from widgets only bring the window forward.
        if let invitation = PairingLink(url.absoluteString) { servers?.offer(invitation) }
        continue
      } else if url.scheme?.lowercased() == "magnet" {
        addMagnet(url.absoluteString)
      } else if url.isFileURL {
        openTorrentFile(url)
      } else if let scheme = url.scheme?.lowercased(), let web, ["http", "https", "ftp", "ftps", "sftp"].contains(scheme) {
        // One place decides what it is, and hands it on: see WebDownloadStore.open.
        Task { await web.open(url) }
      } else if let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" {
        Task { await downloadTorrent(from: url) }
      }
    }
  }

  /// Films and songs from other apps go to Video & Audio, where their format can be chosen.
  /// - Parameter moving: For copies that were made for this.
  func share(_ files: [URL], moving: Bool = false) {
    guard let shared = media?.shared else { return }
    // Shows right away where they'll be.
    sidebarSelection = .media
    Task {
      var links: [String] = []
      for file in files {
        let scoped = file.startAccessingSecurityScopedResource()
        defer { if scoped { file.stopAccessingSecurityScopedResource() } }
        do {
          // They can be large, and from another disk.
          links.append(try await Task.detached { try shared.take(file, moving: moving) }.value)
        } catch {
          presentedError = PresentedError(title: String(localized: "Couldn’t Open “\(file.lastPathComponent)”"), message: error.localizedDescription)
        }
      }
      if !links.isEmpty { downloadMedia(from: links.joined(separator: "\n")) }
    }
  }

  func openTorrentFile(_ url: URL) {
    let scoped = url.startAccessingSecurityScopedResource()
    defer { if scoped { url.stopAccessingSecurityScopedResource() } }
    do {
      if let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize, size > LimitedLoader.torrentLimit { throw LimitedLoader.Problem.tooLarge }
      let data = try Data(contentsOf: url)
      try enqueue(data: data, sourceName: url.lastPathComponent)
    } catch {
      presentedError = PresentedError(title: String(localized: "Couldn’t Open “\(url.lastPathComponent)”"), message: error.localizedDescription)
    }
  }

  /// - Returns: What adds it, unless the person chooses its options first.
  @discardableResult
  func enqueue(data: Data, sourceName: String, isAutomatic: Bool = false) throws -> Task<Bool, Never>? {
    let metainfo = try Metainfo(data: data)
    // On a paired server that's shown, with its folders and categories (TorrentStore+Remote.swift). What adds by itself stays here.
    if !isAutomatic, let remote { return addOnServer(remote, data: data, metainfo: metainfo, sourceName: sourceName) }
    if settings.showAddOptions {
      pendingTorrents.append(PendingTorrent(data: data, metainfo: metainfo, sourceName: sourceName))
    } else {
      // A category that decides where it goes asks nobody.
      let facts = TransferFacts(info: metainfo.info, trackers: metainfo.trackerTiers.flatMap { $0 })
      guard let place = categories.placeForAdding(facts, named: metainfo.info.name, isAutomatic: isAutomatic) else { return nil }
      var options = AddTorrentOptions()
      options.save(to: place.location)
      options.placeIsChosen = place.isChosen
      return add(data: data, options: options)
    }
    return nil
  }

  /// What an address leads to if it isn't a torrent: a web page, a film or a song.
  struct IsMedia: Error {}

  /// Loads a torrent file from the web.
  nonisolated static func torrent(at url: URL) async throws -> Data {
    try await LimitedLoader.load(url, limit: LimitedLoader.torrentLimit) { response in
      if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) { throw URLError(.badServerResponse) }
      let type = response.mimeType?.lowercased() ?? ""
      if type == "text/html" || type.hasPrefix("video/") || type.hasPrefix("audio/") { throw IsMedia() }
    }.0
  }

  /// - Parameter isQuiet: Says nothing if it doesn't work, because it's tried again.
  /// - Returns: Whether the torrent was added, or handed to the person to choose its options.
  @discardableResult
  func downloadTorrent(from url: URL, isAutomatic: Bool = false, isQuiet: Bool = false) async -> Bool {
    do {
      return try await enqueue(data: try await Self.torrent(at: url), sourceName: url.lastPathComponent, isAutomatic: isAutomatic)?.value ?? true
    } catch is IsMedia where !isAutomatic {
      // Offers to download its video or audio.
      downloadMedia(from: url.absoluteString)
      return true
    } catch {
      // Many sites turn away whoever they don't know. The downloader does know them, and can say what's wrong.
      if !isAutomatic, url.pathExtension.lowercased() != "torrent" {
        downloadMedia(from: url.absoluteString)
        return true
      }
      if !isQuiet {
        let reason = error is IsMedia ? URLError(.cannotParseResponse) : error
        presentedError = PresentedError(title: String(localized: "Couldn’t Download the Torrent"), message: reason.localizedDescription)
      }
      return false
    }
  }

  /// Shows Video & Audio, ready for a link, or looking one up right away.
  func downloadMedia(from link: String = "") {
    mediaDraft = link
    sidebarSelection = .media
    mediaRequest += 1
  }

  /// - Returns: Whether it's among the transfers now, which it also is if it was there before.
  @discardableResult
  func add(data: Data, options: AddTorrentOptions) -> Task<Bool, Never> {
    Task {
      do {
        let id = try await session.add(torrentFile: data, options: options)
        selection = [id]
        return true
      } catch {
        presentedError = PresentedError(title: String(localized: "Couldn’t Add the Torrent"), message: error.localizedDescription)
        if case SessionError.duplicate = error { return true }
        return false
      }
    }
  }

  /// - Parameter options: Leave out for links that were opened or pasted, which may need to ask for a folder.
  /// - Returns: What adds them, and whether all are among the transfers then. Nil if the person chooses their options first.
  @discardableResult
  func addMagnet(_ text: String, options: AddTorrentOptions? = nil) -> Task<Bool, Never>? {
    let links = text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    guard !links.isEmpty else { return nil }
    #if os(macOS)
    let asks = settings.showAddOptions
    #else
    let asks = settings.showAddOptions || settings.asksWhereToSave
    #endif
    // Links that were opened or pasted while a paired server is shown go there (TorrentStore+Remote.swift).
    if options == nil, let remote { return addOnServer(remote, magnets: links, asks: asks) }
    // A link from another app or a web page shows its options first, like a torrent file. Nothing starts by itself.
    if options == nil, asks {
      magnetDraft = links.joined(separator: "\n")
      isAddingMagnet = true
      return nil
    }
    var options = options ?? AddTorrentOptions()
    if options.saveDirectory == nil, options.destination == nil {
      let name = links.count == 1 ? (try? MagnetLink(links[0]))?.displayName : nil
      guard let place = categories.placeForAdding(links: links, named: name) else { return nil }
      options.save(to: place.location)
      options.placeIsChosen = place.isChosen
    }
    let final = options
    return Task {
      var isThere = true
      for link in links {
        do {
          let id = try await session.add(magnet: link, options: final)
          noteLinkForSpace(id, options: final)
          selection = [id]
        } catch {
          presentedError = PresentedError(title: String(localized: "Couldn’t Add the Magnet Link"), message: error.localizedDescription)
          if case SessionError.duplicate = error { continue }
          isThere = false
        }
      }
      return isThere
    }
  }

  /// Reads a magnet link or torrent URL from the pasteboard.
  func paste() {
    #if os(macOS)
    let pasteboard = NSPasteboard.general
    if let urls = pasteboard.readObjects(forClasses: [NSURL.self]) as? [URL], !urls.isEmpty {
      open(urls)
    } else if let text = pasteboard.string(forType: .string) {
      paste(text)
    }
    #else
    if let text = UIPasteboard.general.string { paste(text) }
    #endif
  }

  /// Adds the magnet link or address in some text.
  func paste(_ text: String) {
    if let web, web.hasLinks(in: text) {
      // Also many links and numbered series, each kind where it belongs: see WebDownloadStore.open(text:).
      Task { await web.open(text: text) }
    } else if text.lowercased().contains("magnet:?") {
      addMagnet(text)
    } else if text.contains("://"), let url = YTDLP.webURL(text) {
      open([url])
    }
  }

  // MARK: Actions

  private func perform(_ work: @escaping @Sendable (TorrentSession) async -> Void) {
    let session = self.session
    Task { await work(session) }
  }

  func resume(_ ids: [TorrentID]) { if remote != nil { return sendToServer("torrent.resume", ids, .resume) }; perform { await $0.resume(ids) } }
  func pause(_ ids: [TorrentID]) { if remote != nil { return sendToServer("torrent.pause", ids, .pause) }; perform { await $0.pause(ids) } }
  func stop(_ ids: [TorrentID]) { if remote != nil { return sendToServer("torrent.stop", ids, .stop) }; perform { await $0.stop(ids) } }
  func forceStart(_ ids: [TorrentID]) { if remote != nil { return sendToServer("torrent.forceStart", ids, .forceStart) }; perform { await $0.forceStart(ids) } }
  func recheck(_ ids: [TorrentID]) { if remote != nil { return sendToServer("torrent.recheck", ids, .recheck) }; perform { await $0.recheck(ids) } }
  /// Pauses checks of local data, which go on from where they got to, also after a restart.
  func pauseCheck(_ ids: [TorrentID]) { if remote != nil { return sendToServer("check.pause", ids) }; perform { await $0.pauseChecking(ids) } }
  func resumeCheck(_ ids: [TorrentID]) { if remote != nil { return sendToServer("check.resume", ids) }; perform { await $0.resumeChecking(ids) } }
  func reannounce(_ ids: [TorrentID]) { if remote != nil { return sendToServer("torrent.reannounce", ids) }; perform { await $0.reannounce(ids) } }
  /// Asks the router again at once to open the listening port. A shown server asks its own (ServerMirror+Pages.swift).
  func retryPortMapping() {
    guard remote == nil else {
      shownPages?.retryPortMapping()
      return
    }
    perform { await $0.retryPortMapping() }
  }
  func pauseAll() {
    if remote != nil { return sendToServer("torrent.pauseAll", torrents.map(\.id), .pause, includingIDs: false) }
    media?.pauseAll()
    web?.pauseAll()
    perform { await $0.pauseAll() }
  }
  func resumeAll() {
    if remote != nil { return sendToServer("torrent.resumeAll", torrents.filter(\.canResume).map(\.id), .resume, includingIDs: false) }
    media?.resumeAll()
    web?.resumeAll()
    perform { await $0.resumeAll() }
  }
  func setSequential(_ ids: [TorrentID], _ value: Bool) {
    if remote != nil { return sendToServer("torrent.setSequential", ids, .sequential(value), ["on": .bool(value)]) }
    perform { await $0.setSequential(ids, value) }
  }
  func setPriority(_ ids: [TorrentID], _ priority: TransferPriority) {
    if remote != nil { return sendToServer("torrent.setPriority", ids, .priority(priority), ["priority": .integer(Int64(priority.rawValue))]) }
    perform { await $0.setPriority(ids, priority) }
  }
  func moveInQueue(_ ids: [TorrentID], to position: Int) {
    if remote != nil { return sendToServer("torrent.moveInQueue", ids, .queue(to: position), ["to": .integer(Int64(position))]) }
    perform { await $0.moveInQueue(ids, to: position) }
  }

  func toggleAlternativeSpeeds() {
    settings.alternativeSpeedsEnabled.toggle()
  }

  func togglePause(_ ids: [TorrentID]) {
    let chosen = torrents.filter { ids.contains($0.id) }
    if chosen.contains(where: { $0.activity == .paused || $0.activity == .stopped || $0.activity == .error }) {
      resume(ids)
    } else {
      pause(ids)
    }
  }

  func requestRemoval(_ ids: [TorrentID], deleteData: Bool) {
    guard !ids.isEmpty else { return }
    let names = torrents.filter { ids.contains($0.id) }.map(\.name)
    if settings.confirmRemoval || deleteData {
      removalRequest = RemovalRequest(ids: ids, deleteData: deleteData, names: names)
    } else {
      // An unfinished file in the cloud goes either way: nothing could continue it. On a server, deleting it needs the right to manage.
      remove(ids, deleteData: isInCloud(ids) && allowsShown("torrent.remove", ["deleteData": true]))
    }
  }

  func remove(_ ids: [TorrentID], deleteData: Bool) {
    selection.subtract(ids)
    if remote != nil { return sendToServer("torrent.remove", ids, .remove, ["deleteData": .bool(deleteData)]) }
    perform { await $0.remove(ids, deleteData: deleteData) }
  }

  func setLabels(_ ids: [TorrentID], adding label: String?, removing removed: String? = nil) {
    let chosen = torrents.filter { ids.contains($0.id) }
    if remote != nil { return relabelOnServer(chosen, adding: label, removing: removed) }
    perform { session in
      for torrent in chosen {
        var labels = torrent.labels
        if let removed { labels.removeAll { $0 == removed } }
        if let label, !labels.contains(label) { labels.append(label) }
        await session.setLabels(torrent.id, labels)
      }
    }
  }

  /// Moves the transfers' files there as one batch, which the library notes before anything moves: its progress is in
  /// `categories.batches`, it can be undone, and after Swirl was closed in the middle it goes on (TorrentSession+Moving.swift).
  /// What couldn't be moved is in the batch's failures, which the screens show.
  @discardableResult
  func move(_ ids: [TorrentID], to directory: URL) async -> String {
    // The picker's own URL, which on iPhone and iPad carries the access that has to be kept.
    FolderAccess.remember(directory)
    return await categories.move(ids, to: directory)
  }

  /// Asks for a folder, then moves the transfers' files there.
  func chooseDestination(for ids: [TorrentID]) {
    // A folder on the server is named, not picked here: ServerFolderSheet.
    if let servers, remote != nil { return servers.moveTarget = ids }
    #if os(macOS)
    let panel = NSOpenPanel()
    panel.canChooseDirectories = true
    panel.canChooseFiles = false
    panel.canCreateDirectories = true
    panel.prompt = String(localized: "Move")
    panel.message = String(localized: "Choose a new location for the downloaded files.")
    guard panel.runModal() == .OK, let url = panel.url else { return }
    // With its progress in the bar below the list, and in Edit › Undo.
    CategoryBatches.run(String(localized: "Move Files"), nil, categories) { categories in
      FolderAccess.remember(url)
      return await categories.move(ids, to: url)
    }
    #else
    moveTarget = ids
    #endif
  }

  /// Whether these went to the cloud, so there's nothing of them on this Mac.
  /// Removes transfers and everything they downloaded, from this device and from the cloud. One whose files can't be deleted
  /// there stays in the list, to try again.
  func removeWithFiles(_ ids: [TorrentID]) async {
    selection.subtract(ids)
    // The server deletes them, there and in its cloud, and keeps what it can't delete in its list.
    if remote != nil { return sendToServer("torrent.remove", ids, .remove, ["deleteFiles": true]) }
    var done = ids
    for id in ids {
      do { try await session.deleteSentFiles(of: id) } catch {
        done.removeAll { $0 == id }
        presentedError = PresentedError(title: String(localized: "Couldn’t Delete Everything"), message: error.localizedDescription)
      }
    }
    await session.remove(done, deleteData: true)
    cloud?.changes += 1
  }

  /// Whether files of any of these are in the cloud.
  func reachesCloud(_ ids: [TorrentID]) -> Bool { torrents.contains { ids.contains($0.id) && $0.destination != nil } }

  func isInCloud(_ ids: [TorrentID]) -> Bool {
    let chosen = torrents.filter { ids.contains($0.id) }
    return !chosen.isEmpty && chosen.allSatisfy { $0.destination != nil }
  }

  /// Transfers that are still being saved to a connection.
  func unfinished(in account: UUID) -> [TorrentSnapshot] { torrents.filter { $0.cloud?.account == account && !$0.isComplete } }

  /// Removes a connection. Downloads on their way there stop and say why.
  func removeConnection(_ id: UUID) async throws {
    // One of a shown server's goes there, which lets go of what used it there. Nothing of this device's own uses it.
    if let mirror = shownMirror { return try await mirror.cloud.remove(id) }
    try await cloud?.remove(id)
    await session.destinationsChanged(for: unfinished(in: id).map(\.id))
    uploads?.removeAll(in: id)
    media?.connectionRemoved(id)
    web?.connectionRemoved(id)
    if settings.downloadCloud?.account == id { settings.downloadCloud = nil }
  }

  /// Shows a connection's details, open for changes.
  func editConnection(_ id: UUID) {
    cloud?.openForms.insert(id.uuidString)
    sidebarSelection = .cloud
  }

  /// A connection has new keys, so transfers that wait or failed with the old ones can go on.
  func connectionChanged(_ id: UUID) {
    let ids = unfinished(in: id).map(\.id)
    perform { await $0.destinationsChanged(for: ids) }
    uploads?.connectionChanged(id)
  }

  /// Shows a cloud folder in the main window.
  func show(_ location: CloudLocation) {
    guard cloud?.account(location.account) != nil else { return }
    cloud?.shownFolder = location
    sidebarSelection = .cloudAccount(location.account)
  }

  /// Shows the files in Finder, or in the cloud if that's where they are.
  func revealInFinder(_ ids: [TorrentID]) {
    // The files are on the server, where nothing of this device can show them.
    if remote != nil { return }
    if isInCloud(ids), let location = torrents.first(where: { ids.contains($0.id) })?.cloud { return show(location) }
    let session = self.session
    Task {
      var urls: [URL] = []
      for id in ids {
        if let details = await session.details(for: id), let url = details.contentURL {
          urls.append(FileManager.default.fileExists(atPath: url.path) ? url : url.deletingLastPathComponent())
        } else if let torrent = torrents.first(where: { $0.id == id }) {
          urls.append(URL(filePath: torrent.savePath))
        }
      }
      #if os(macOS)
      NSWorkspace.shared.activateFileViewerSelecting(urls)
      #else
      if let url = urls.first { FilesApp.show(url) }
      #endif
    }
  }

  func copyMagnetLinks(_ ids: [TorrentID]) {
    let links = torrents.filter { ids.contains($0.id) }.map(\.magnetURI)
    #if os(macOS)
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(links.joined(separator: "\n"), forType: .string)
    #else
    UIPasteboard.general.string = links.joined(separator: "\n")
    #endif
  }

  func select(_ id: TorrentID) {
    sidebarSelection = .filter(.all)
    selection = [id]
  }
}
