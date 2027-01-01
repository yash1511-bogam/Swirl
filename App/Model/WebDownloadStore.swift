#if canImport(AppKit)
import AppKit
#endif
import CloudStorage
import DownloadKit
import Foundation
import NetworkRoute
import Observation
import TorrentEngine

/// What the app keeps about a web download beside what DownloadKit keeps: its category, where in the cloud it goes, the page
/// it came from, and what happened once it was done.
struct WebDownloadNote: Codable, Equatable {
  var id: String
  var category: String?
  /// The cloud folder it goes to.
  var cloud: CloudLocation?
  /// Where it is in the cloud once it's complete, which can differ from what was asked for if the name was taken by then.
  var cloudFile: String?
  /// The page it was linked on, which a new link is looked for on when this one expires.
  var page: String?
  /// Whether a name and password, cookies or headers for it are in the encrypted store.
  var hasSignIn = false
  /// The service loads it itself, so its bytes don't pass through this device.
  var letsServiceFetch = false
  /// It waits while the queue's conditions or a time plan hold back every transfer, and goes on afterwards.
  var isHeld = false
  /// Its end was told and its category's actions were done, so that neither happens twice, also after a restart.
  var isSettled = false
  /// Where the finished file goes, while it's loaded into the folder for unfinished downloads. Nil once it's there.
  var finalFolder: String?
  /// The system's own downloads load part of it while the app is suspended (iOS).
  var isWithSystem = false
  /// What the category's actions did, and what went wrong with them.
  var results: [String] = []
  var problems: [String] = []

  init(id: String) { self.id = id }

  private enum CodingKeys: String, CodingKey {
    case id, category, cloud, cloudFile, page, hasSignIn, letsServiceFetch, isHeld, isSettled, results, problems, finalFolder, isWithSystem
  }

  /// Only the ID has to be there, so that notes of later versions still open.
  init(from decoder: any Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    id = try c.decode(String.self, forKey: .id)
    category = try c.decodeIfPresent(String.self, forKey: .category)
    cloud = try? c.decodeIfPresent(CloudLocation.self, forKey: .cloud)
    cloudFile = try c.decodeIfPresent(String.self, forKey: .cloudFile)
    page = try c.decodeIfPresent(String.self, forKey: .page)
    hasSignIn = try c.decodeIfPresent(Bool.self, forKey: .hasSignIn) ?? false
    letsServiceFetch = try c.decodeIfPresent(Bool.self, forKey: .letsServiceFetch) ?? false
    isHeld = try c.decodeIfPresent(Bool.self, forKey: .isHeld) ?? false
    isSettled = try c.decodeIfPresent(Bool.self, forKey: .isSettled) ?? false
    finalFolder = try? c.decodeIfPresent(String.self, forKey: .finalFolder)
    isWithSystem = (try? c.decodeIfPresent(Bool.self, forKey: .isWithSystem)) ?? false
    results = try c.decodeIfPresent([String].self, forKey: .results) ?? []
    problems = try c.decodeIfPresent([String].self, forKey: .problems) ?? []
  }
}

/// A web download as the screens show it: what DownloadKit says, with what the app adds.
struct WebDownload: Identifiable, Equatable {
  var status: DownloadStatus
  var note: WebDownloadNote
  /// Why it waits, while the queue's conditions or a time plan hold back every transfer.
  var waiting: WaitReason?
  /// What a paired server says about one of its own, in its words, which this device shows as they are (ServerMirror+Web.swift).
  var words: ServerWords?

  var id: String { status.id.rawValue }
  var name: String { status.name }
  var state: DownloadState { status.state }
  var canPause: Bool { [.queued, .connecting, .downloading].contains(status.state) }
  var canResume: Bool { status.state == .paused || status.state == .failed }
  var isActive: Bool { canPause || status.state == .checking }
  /// The finished file on this device.
  var fileURL: URL? { status.state == .done && note.cloud == nil ? status.file : nil }
  var cloudLocation: CloudLocation? {
    guard let cloud = note.cloud else { return nil }
    return note.cloudFile.map { CloudLocation(account: cloud.account, path: $0) } ?? cloud
  }

  /// Why nothing moves, in words: what holds back everything, what DownloadKit says, or its turn in the queue.
  var reason: String? {
    if note.isHeld, let waiting { return waiting.message }
    if let notice = status.notice { return notice }
    if note.isWithSystem, state != .done { return String(localized: "iOS downloads part of it by itself, also while Swirl isn’t open.") }
    if status.state == .queued { return String(localized: "Waiting for its turn.") }
    return nil
  }
}

/// How the person wants new web downloads, from the add sheet or a link that was opened.
struct WebDownloadOptions {
  /// Nil for the category's place, or else the usual one.
  var location: SaveLocation?
  /// Nil lets the category rules decide.
  var category: String?
  /// For a single file.
  var name: String?
  /// A checksum as the person pasted it, for a single file.
  var checksum: String?
  /// Other addresses of the same single file.
  var mirrors: [String] = []
  var signIn: DownloadSignIn?
  /// The most connections to one server, nil for the standard.
  var connections: Int?
  /// Bytes per second, besides the limits for everything.
  var speedLimit: Int?
  /// Lets a service that can load files itself do so. Then it can't be checked here.
  var letsServiceFetch = false
  /// Nil: the category or the setting for starting transfers decides.
  var startsPaused: Bool?
  /// The person typed the address, so it may be on this device or in the same network.
  var typedByPerson = false
  /// The page the links are on.
  var page: URL?
}

/// Ordinary web downloads, the third kind of transfer next to torrents and media: one link, lists of links, numbered series,
/// the files linked on a page or listed in a Metalink file, to a folder or straight to the cloud.
///
/// DownloadKit does the downloading. This hands it what the app has: the network route, the engine's memory budget and the
/// limits for everything (which torrents use too), the encrypted store for sign-ins, cloud connections as destinations and as
/// SFTP and FTP servers, the queue's number of active downloads and its conditions, and categories with what they do once
/// a file is done. It's the same on every device; the Android bridge reads it as JSON.
@Observable
@MainActor
final class WebDownloadStore {
  /// In the order of the queue.
  private(set) var downloads: [WebDownload] = []
  /// What holds back every web download now, if anything does: the queue's conditions or a time plan.
  private(set) var waiting: WaitReason?
  private(set) var hasLoaded = false
  /// Downloads that are done, while they're put in their folder and unpacked: work until that's over (WorkMonitor.swift).
  /// Counted, because a leftover of the last time can be put in place while the same one finishes.
  private(set) var finishing: [String: Int] = [:]
  /// A page whose linked files wait to be chosen by kind (`offerPage`).
  var pageOffer: PageOffer?
  /// Whether a screen shows `pageOffer`. Until one does, a page goes to the media downloader, which looks at it.
  @ObservationIgnored var showsPageOffers = false
  /// Why the system can't go on with web downloads while the app isn't open, where it has downloads of its own (iOS).
  var systemNotice: String?
  /// The system's own downloads, which load what's lent to them while the app is suspended (iOS).
  @ObservationIgnored weak var system: (any SystemDownloads)?
  /// The paired server whose web downloads this copy shows, or nil for this device's own (ServerMirror+Web.swift).
  @ObservationIgnored weak var server: ServerMirrorWeb?

  @ObservationIgnored var onChange: (() -> Void)?
  @ObservationIgnored var onCompletion: ((WebDownload) -> Void)?
  @ObservationIgnored var onFailure: ((WebDownload, String) -> Void)?
  /// A category asks to tell the person what was done.
  @ObservationIgnored var onNotify: ((_ title: String, _ body: String, _ id: String) -> Void)?
  /// A category's Shortcut (Apple) or broadcast (Android), with the finished file. False if it has to wait until the app is
  /// in front, which is tried again by `appBecameActive`.
  @ObservationIgnored var onAutomation: ((_ name: String, _ download: WebDownload) -> Bool)?
  @ObservationIgnored var onRevealCloud: ((CloudLocation) -> Void)?

  // Internal for the store's extensions in other files, such as WebDownloadStore+System.swift.
  @ObservationIgnored weak var store: TorrentStore?
  @ObservationIgnored let settings: AppSettings
  @ObservationIgnored private let cloud: CloudStore
  @ObservationIgnored let folder: URL
  @ObservationIgnored let engine: DownloadEngine
  @ObservationIgnored let inspector: LinkInspector
  @ObservationIgnored let signIns: WebSignIns
  @ObservationIgnored private let places: CloudDownloadPlaces
  @ObservationIgnored let pages: WebPages
  @ObservationIgnored var statuses: [DownloadID: DownloadStatus] = [:]
  @ObservationIgnored var notes: [String: WebDownloadNote] = [:]
  @ObservationIgnored private var updates: Task<Void, Never>?
  @ObservationIgnored private var counting: Task<Void, Never>?
  @ObservationIgnored private var saving: Task<Void, Never>?
  /// What each had received when the traffic was last counted.
  @ObservationIgnored private var counted: [String: Int64] = [:]
  /// Shortcuts that wait until the app is in front.
  @ObservationIgnored private var automations: [(name: String, download: WebDownload)] = []
  @ObservationIgnored private var isStarted = false
  @ObservationIgnored private var isShowingSamples = false

  private var notesURL: URL { folder.appending(path: "Notes.json", directoryHint: .notDirectory) }
  /// Where archives are unpacked first. What an interruption left there is removed at the next start.
  private var unpackingFolder: URL { folder.appending(path: "Unpacking", directoryHint: .isDirectory) }

  /// - Parameter folder: Where web downloads keep what they need to go on, such as a folder in Application Support.
  /// - Parameter deviceAddresses: This device's own addresses where the system can't say them here (Android).
  init(store: TorrentStore, cloud: CloudStore, folder: URL, deviceAddresses: (@Sendable () -> [String])? = nil) {
    self.store = store
    settings = store.settings
    self.cloud = cloud
    self.folder = folder
    let signIns = WebSignIns(vault: SecretFile(url: folder.appending(path: "Sign-ins.vault", directoryHint: .notDirectory)))
    let places = CloudDownloadPlaces { [weak cloud] account in
      guard let cloud else { return nil }
      return await cloud.drive(account)
    } limit: { [weak cloud] in await cloud?.uploadLimit }
    let pages = WebPages()
    let network = RoutedDownloadNetwork(deviceAddresses: deviceAddresses)
    let sources: [String: any DownloadSource] = [
      "sftp": CloudDownloadSource(provider: .sftp, places: places), "ftp": CloudDownloadSource(provider: .ftp, places: places),
      "ftps": CloudDownloadSource(provider: .ftp, places: places),
    ]
    let inspector = LinkInspector(network: network, sources: sources)
    var configuration = DownloadEngine.Configuration(folder: folder.appending(path: "Engine", directoryHint: .isDirectory))
    configuration.network = network
    configuration.memory = store.session.webDownloadMemory
    configuration.bandwidth = store.session.webDownloadBandwidth
    configuration.signIns = signIns
    configuration.streams = places
    configuration.sources = sources
    configuration.renewLink = { id, url in await pages.renew(id, url, with: inspector) }
    configuration.activeDownloads = Self.activeLimit(store.settings.maxActiveDownloads)
    engine = DownloadEngine(configuration: configuration)
    self.signIns = signIns
    self.places = places
    self.pages = pages
    self.inspector = inspector
  }

  /// Opens what was saved, and goes on with what was running when the app ended, also by a forced quit or a crash.
  func start() {
    guard !isStarted, !isShowingSamples else { return }
    isStarted = true
    notes = Dictionary((SavedList.load([WebDownloadNote].self, from: notesURL) ?? []).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    pages.replace(notes.values.compactMap { note in note.page.flatMap(URL.init(string:)).map { (note.id, $0) } })
    try? FileManager.default.removeItem(at: unpackingFolder)
    let engine = engine, signIns = signIns, cloud = cloud
    updates = Task { [weak self] in
      // Sign-ins and cloud connections are there before anything that needs them goes on.
      await cloud.load()
      self?.followAccounts()
      await signIns.load()
      let stream = await engine.updates()
      await engine.restore()
      self?.hasLoaded = true
      self?.followQueue()
      self?.placeLeftovers()
      self?.system?.loaded()
      for await event in stream { self?.apply(event) }
    }
    counting = Task { [weak self] in
      while !Task.isCancelled {
        try? await Task.sleep(for: .seconds(5))
        self?.countTraffic()
      }
    }
  }

  /// Stops everything for the app to quit. What runs goes on after the next start.
  func shutdown() async {
    updates?.cancel()
    counting?.cancel()
    countTraffic()
    save()
    await saving?.value
    await engine.shutdown()
  }

  // MARK: What's what

  /// What a link leads to, as far as its server says: the one place that decides between a torrent, a magnet link, a page
  /// with a video, another page, a Metalink file and a file. Nil if it isn't an address.
  func inspect(_ link: String, typedByPerson: Bool = false, signIn: DownloadSignIn? = nil) async -> LinkFacts? {
    if let server { return await server.inspect(link, typedByPerson: typedByPerson, signIn: signIn) }
    guard let url = Self.address(link) else { return nil }
    return await inspector.inspect(url, signIn: signIn, typedByPerson: typedByPerson)
  }

  /// Hands a link to the part of the app that takes what it is: torrents, video and audio, or a web download. `choice` is
  /// what the person chose instead, where they did; it's only taken if the link can be that.
  func open(_ url: URL, as choice: LinkFacts.Kind? = nil, options: WebDownloadOptions = WebDownloadOptions()) async {
    if url.scheme?.lowercased() == "magnet" { return await take(LinkBatch(links: [url]), first: nil, choice: nil, options: options) }
    // A server's copy asks the server what it is, and the server adds it.
    let facts: LinkFacts
    if server == nil {
      facts = await inspector.inspect(url, signIn: options.signIn, typedByPerson: options.typedByPerson)
    } else {
      facts = await inspect(url.absoluteString, typedByPerson: options.typedByPerson, signIn: options.signIn) ?? LinkFacts(kind: .file, url: url, isConfirmed: false)
    }
    await take(LinkBatch(links: [facts.kind == .magnet ? facts.url : url]), first: facts, choice: choice, options: options)
  }

  /// The links in pasted or dropped text, with numbered series written out. The first one is asked what it is, and the
  /// others go the same way; magnet links go to the torrents.
  func open(text: String, options: WebDownloadOptions = WebDownloadOptions()) async {
    let batch = LinkBatch(text: text)
    guard let first = batch.others.first else { return await take(batch, first: nil, choice: nil, options: options) }
    let typed = options.typedByPerson && batch.others.count == 1
    let facts: LinkFacts
    if server == nil {
      facts = await inspector.inspect(first, signIn: options.signIn, typedByPerson: typed)
    } else {
      facts = await inspect(first.absoluteString, typedByPerson: typed, signIn: options.signIn) ?? LinkFacts(kind: .file, url: first, isConfirmed: false)
    }
    await take(batch, first: facts, choice: nil, options: options)
  }

  /// Whether some text has addresses that aren't magnet links: web, FTP or SFTP, also as numbered series.
  func hasLinks(in text: String) -> Bool { !LinkBatch(text: text, limit: 1_000).others.isEmpty }

  private func take(_ batch: LinkBatch, first: LinkFacts?, choice: LinkFacts.Kind?, options: WebDownloadOptions) async {
    guard let store else { return }
    if !batch.magnets.isEmpty { store.addMagnet(batch.magnets.map(\.absoluteString).joined(separator: "\n")) }
    guard let first, !batch.others.isEmpty else { return }
    let kind = first.choosing(choice)
    var chosen = first
    chosen.kind = kind
    do {
      switch batch.handler(first: chosen) {
      case .torrents:
        for link in batch.others { await store.downloadTorrent(from: link) }
      case .media:
        store.downloadMedia(from: batch.others.map(\.absoluteString).joined(separator: "\n"))
      case .pageFiles:
        await offerPage(chosen, options: options)
      case .webDownloads where kind == .metalink && batch.others.count == 1:
        try await addMetalink(first.url, options: options)
      case .webDownloads:
        try await add(batch.others, options: options, facts: batch.others.count == 1 ? first : nil)
      }
    } catch {
      store.presentedError = PresentedError(title: String(localized: "Couldn’t Add the Download"), message: error.localizedDescription)
    }
  }

  /// The files linked on a page, to choose from by kind.
  func pageLinks(_ link: String, signIn: DownloadSignIn? = nil, typedByPerson: Bool = false) async throws -> PageLinks {
    if let server { return try await server.pageLinks(link, signIn: signIn, typedByPerson: typedByPerson) }
    guard let url = Self.address(link) else { throw DownloadError.notWebAddress }
    return try await inspector.pageLinks(url, signIn: signIn, typedByPerson: typedByPerson)
  }

  /// Adds the files of the chosen kinds that a page links to. They're asked for with the page as where they came from, and
  /// a sign-in for the page's site goes to those on the same site only.
  @discardableResult
  func add(page: PageLinks, from address: URL, kinds: Set<ContentKind>, options: WebDownloadOptions = WebDownloadOptions()) async throws -> [String] {
    if let server { return try await server.add(page: page, from: address, kinds: kinds, options: options) }
    let links = DownloadPlanner.links(on: page, kinds: kinds)
    let batch = LinkBatch(links: links)
    if !batch.magnets.isEmpty { store?.addMagnet(batch.magnets.map(\.absoluteString).joined(separator: "\n")) }
    var options = options
    options.page = address
    options.name = nil
    options.checksum = nil
    options.mirrors = []
    return try await add(batch.others, options: options)
  }

  // MARK: Adding

  /// Adds a download for each address: web, FTP or SFTP. Magnet links among them go to the torrents.
  /// - Parameter facts: What `inspect` found about a single address, which helps the category rules decide.
  /// - Returns: The IDs of the new downloads.
  @discardableResult
  func add(_ links: [URL], options: WebDownloadOptions = WebDownloadOptions(), facts: LinkFacts? = nil) async throws -> [String] {
    if let server { return try await server.add(links, options: options) }
    let batch = LinkBatch(links: links)
    if !batch.magnets.isEmpty { store?.addMagnet(batch.magnets.map(\.absoluteString).joined(separator: "\n")) }
    guard !batch.others.isEmpty else { return [] }
    var digests: [DownloadDigest] = []
    if let text = options.checksum?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
      guard let digest = DownloadDigest(text: text) else { throw WebDownloadProblem.unreadableChecksum }
      digests = [digest]
    }
    let single = batch.others.count == 1
    let category = decideCategory(options.category, for: batch.others[0], facts: single ? facts : nil, name: single ? options.name : nil)
    var order = DownloadOrder(links: batch.others, destination: .folder(settings.downloadFolder))
    order.name = options.name
    order.digests = digests
    order.mirrors = options.mirrors.compactMap(Self.address)
    order.size = single ? facts?.size : nil
    order.signIn = options.signIn
    order.signInSite = options.page
    order.referrer = options.page
    order.typedByPerson = options.typedByPerson
    order.connections = options.connections
    order.speedLimit = options.speedLimit ?? category?.downloadLimit
    order.letsDestinationFetch = options.letsServiceFetch
    return try await add(DownloadPlanner.plan(order), options: options, category: category, start: startsNow(options, category))
  }

  /// Whether new ones start at once: the person's choice, a category that adds paused, or the setting for all transfers.
  private func startsNow(_ options: WebDownloadOptions, _ category: TransferCategory?) -> Bool {
    if let paused = options.startsPaused { return !paused }
    return category?.startsPaused != true && settings.startAutomatically
  }

  /// Adds the files a Metalink file lists, each with its mirrors, checksums and parts. One that's also a torrent goes to the
  /// transfers instead, and loads from the swarm and its mirrors at once (WebDownloadStore+Torrents.swift).
  /// - Returns: The IDs of the new web downloads.
  @discardableResult
  func addMetalink(_ url: URL, options: WebDownloadOptions = WebDownloadOptions(), names: Set<String>? = nil) async throws -> [String] {
    if let server { return try await server.addMetalink(url, options: options, names: names) }
    var metalink = try await inspector.metalink(url, signIn: options.signIn, typedByPerson: options.typedByPerson)
    let first = metalink.files.first.map { $0.name }
    let category = decideCategory(options.category, for: url, facts: nil, name: metalink.files.count == 1 ? first : nil)
    let start = startsNow(options, category)
    let location = options.location ?? category.flatMap { store?.categories.place(of: $0.id) } ?? settings.downloadLocation
    let chosen = Array(metalink.files.prefix(DownloadPlanner.limit).filter { names?.contains($0.name) ?? true })
    let torrents = await addTorrents(of: chosen, location: location, options: options, category: category, start: start)
    metalink.files = torrents.files
    let planned = DownloadPlanner.plan(metalink, into: .folder(settings.downloadFolder), names: names, connections: options.connections).map { planned in
      var planned = planned
      planned.request.speedLimit = options.speedLimit ?? category?.downloadLimit
      planned.request.letsDestinationFetch = options.letsServiceFetch
      return planned
    }
    guard !planned.isEmpty else {
      if torrents.added > 0 { return [] }
      throw torrents.problem ?? DownloadError.unreadable(what: String(localized: "This Metalink file doesn’t list any file that can be downloaded."))
    }
    return try await add(planned, options: options, category: category, start: start)
  }

  private func add(_ planned: [PlannedDownload], options: WebDownloadOptions, category: TransferCategory?, start: Bool) async throws -> [String] {
    let location = options.location ?? category.flatMap { store?.categories.place(of: $0.id) } ?? settings.downloadLocation
    if case .folder(let url) = location { FolderAccess.remember(url) }
    // While everything is held back, new ones wait with the rest.
    let isHeld = waiting != nil
    var added: [String] = [], problem: (any Error)?
    // Unfinished files wait in the category's folder for them, or the general one, and move once they're done.
    let unfinished = location.folder.flatMap { unfinishedFolder(for: category, final: $0) }
    for var download in planned {
      let id = download.request.id.rawValue
      var note = WebDownloadNote(id: id)
      switch location {
      case .folder(let url):
        download.request.destination = .folder(unfinished ?? url)
        if unfinished != nil { note.finalFolder = url.path }
      case .cloud(let place): download.request.destination = .stream(CloudDownloadPlaces.place(id: id, location: place))
      }
      note.category = category?.id
      note.cloud = location.cloud
      note.page = options.page?.absoluteString
      // Only a service that can load the file itself is let: a folder, or any other service, gets the bytes as always.
      if download.request.letsDestinationFetch, !(location.cloud.map { places.fetchesByItself(into: $0.account) } ?? false) { download.request.letsDestinationFetch = false }
      note.letsServiceFetch = download.request.letsDestinationFetch
      note.hasSignIn = download.signIn != nil
      note.isHeld = isHeld && start
      notes[id] = note
      if let page = options.page { pages.note(page, for: id) }
      // Before the download can start, which reads it.
      if let signIn = download.signIn { signIns.set(signIn, for: id) }
      do {
        try await engine.add(download.request, start: start && !isHeld)
        added.append(id)
      } catch {
        notes[id] = nil
        signIns.set(nil, for: id)
        problem = problem ?? error
      }
    }
    saveSignIns()
    save()
    if added.isEmpty, let problem { throw problem }
    return added
  }

  /// The category for something being added: the person's choice, or what the rules say about its name, server and size.
  private func decideCategory(_ chosen: String?, for url: URL, facts: LinkFacts?, name: String?) -> TransferCategory? {
    let categories = settings.categories
    if let chosen { return categories.category(chosen) }
    let fileName = name ?? facts?.name ?? url.lastPathComponent
    let size = facts?.size
    let host = url.host(percentEncoded: false).map { [$0.lowercased()] } ?? []
    let transfer = TransferFacts(name: fileName, trackerHosts: host, size: size, kinds: FileKinds([(name: fileName, size: size ?? 1)]), source: .person)
    guard case .category(let id) = categories.decide(transfer) else { return nil }
    return categories.category(id)
  }

  // MARK: Actions

  func pause(_ id: String) {
    if let server { return server.pause(id) }
    guard let download = download(id), download.canPause || download.note.isHeld else { return }
    stopSystem(id)
    change(id) { $0.isHeld = false }
    publish()
    let engine = engine
    Task { await engine.pause(DownloadID(id)) }
  }

  /// Lets a paused or failed one go on where it can, when it's its turn. While everything is held back, it waits with the rest.
  func resume(_ id: String) {
    if let server { return server.resume(id) }
    guard let download = download(id), download.canResume else { return }
    if waiting != nil {
      change(id) { $0.isHeld = true }
      publish()
      return
    }
    let engine = engine
    Task { await engine.resume(DownloadID(id)) }
  }

  func retry(_ id: String) {
    if let server { return server.retry(id) }
    resume(id)
  }

  /// Throws away what arrived, and begins again.
  func startOver(_ id: String) {
    if let server { return server.startOver(id) }
    let engine = engine
    stopSystem(id)
    change(id) { $0.isSettled = false }
    Task { await engine.startOver(DownloadID(id)) }
  }

  func pauseAll() {
    if let server { return server.pauseAll() }
    for download in downloads where download.canPause || download.note.isHeld { pause(download.id) }
  }

  func resumeAll() {
    if let server { return server.resumeAll() }
    for download in downloads where download.canResume { resume(download.id) }
  }

  var canPauseAny: Bool { downloads.contains(where: \.canPause) }
  var canResumeAny: Bool { downloads.contains(where: \.canResume) }

  /// Takes a download off the list. With `deletingFile`, its file goes too, also from the cloud. An unfinished one always goes.
  func remove(_ id: String, deletingFile: Bool = false) async throws {
    if let server { return try await server.remove(id, deletingFile: deletingFile) }
    guard let download = download(id) else { return }
    if deletingFile, download.state == .done, let location = download.cloudLocation, download.note.cloudFile != nil {
      await cloud.load()
      guard let drive = cloud.drive(location.account) else { throw CloudError.connectionRemoved }
      do { try await drive.delete(CloudItem(path: location.path, isFolder: false, size: download.status.size)) } catch CloudError.notFound {}
      cloud.changes += 1
    }
    stopSystem(id)
    await engine.remove(DownloadID(id), deletingFile: deletingFile && download.note.cloud == nil)
    forget(id)
  }

  func removeFinished() {
    if let server { return server.removeFinished() }
    let finished = downloads.filter { $0.state == .done }.map(\.id)
    let engine = engine
    Task {
      for id in finished { await engine.remove(DownloadID(id)) }
      for id in finished { forget(id) }
    }
  }

  /// Moves one to another place in the queue.
  func move(_ id: String, to position: Int) {
    if let server { return server.move(id, to: position) }
    let engine = engine
    Task { await engine.move(DownloadID(id), to: position) }
  }

  /// A speed limit of its own, besides the limits for everything. Nil for none.
  func setSpeedLimit(_ bytesPerSecond: Int?, for id: String) {
    if let server { return server.setSpeedLimit(bytesPerSecond, for: id) }
    let engine = engine
    Task { await engine.setSpeedLimit(bytesPerSecond, for: DownloadID(id)) }
  }

  /// A checksum the person pasted. A finished file is checked against it at once.
  func addChecksum(_ text: String, to id: String) async throws {
    guard let digest = DownloadDigest(text: text) else { throw WebDownloadProblem.unreadableChecksum }
    if let server { return try await server.addChecksum(text, to: id) }
    await engine.addDigest(digest, to: DownloadID(id))
  }

  /// A name and password, cookies or headers for one download, kept only in the encrypted store. One that waited for a
  /// sign-in goes on with it.
  func setSignIn(_ signIn: DownloadSignIn?, for id: String) {
    if let server { return server.setSignIn(signIn, for: id) }
    guard let download = download(id) else { return }
    let signIn = signIn.flatMap { $0.isEmpty ? nil : $0 }
    signIns.set(signIn, for: id)
    saveSignIns()
    change(id) { $0.hasSignIn = signIn != nil }
    switch download.status.error {
    case .needsSignIn?, .signInRefused?, .forbidden?: resume(id)
    default: publish()
    }
  }

  /// Shows a download's file, or its folder in the cloud. False if there's no such download.
  @discardableResult
  func reveal(id: String) -> Bool {
    if let server { return server.reveal(id) }
    guard let download = download(id) else { return false }
    if let location = download.cloudLocation {
      onRevealCloud?(download.state == .done && download.note.cloudFile != nil ? CloudLocation(account: location.account, path: CloudPath.parent(location.path)) : location)
      return true
    }
    guard let url = download.status.file ?? download.status.destination.folder else { return true }
    #if os(macOS)
    if FileManager.default.fileExists(atPath: url.path) {
      NSWorkspace.shared.activateFileViewerSelecting([url])
    } else {
      NSWorkspace.shared.open(url.deletingLastPathComponent())
    }
    #else
    FilesApp.show(FileManager.default.fileExists(atPath: url.path) ? url : url.deletingLastPathComponent())
    #endif
    return true
  }

  #if os(macOS)
  /// Opens a finished file in its default app, or in another.
  func open(id: String, with app: URL? = nil) {
    // A server's file is on the server, which this Mac can't open.
    if let server { return server.notHere(id) }
    guard let url = download(id)?.fileURL, FileManager.default.fileExists(atPath: url.path) else {
      reveal(id: id)
      return
    }
    if let app {
      NSWorkspace.shared.open([url], withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration())
    } else {
      NSWorkspace.shared.open(url)
    }
  }
  #endif

  /// The connection came back, or the device is on another network: connections start again at once, instead of waiting
  /// for theirs to time out.
  func networkRestored() {
    let engine = engine
    Task { await engine.networkChanged(isAvailable: true) }
  }

  /// The app is in front again: Shortcuts that waited for that run now.
  func appBecameActive() {
    let waiting = automations
    automations = []
    for automation in waiting where onAutomation?(automation.name, automation.download) == false { automations.append(automation) }
  }

  /// Stops what was on its way to a connection that's gone.
  func connectionRemoved(_ account: UUID) {
    for download in downloads where download.note.cloud?.account == account && download.state != .done { pause(download.id) }
  }

  // MARK: Combined

  /// Bytes per second of everything that arrives now.
  var downloadRate: Double { downloads.reduce(0) { $0 + ($1.state == .downloading ? $1.status.speed : 0) } }

  /// Whether anything uses the network or the disk now, for keeping the device awake: also a file that's done and is put
  /// in its folder, maybe on another drive, or unpacked.
  var isMoving: Bool { !isShowingSamples && (downloads.contains { $0.state.isRunning } || !finishing.isEmpty) }

  func beginFinishing(_ id: String) { finishing[id, default: 0] += 1 }

  func endFinishing(_ id: String) {
    guard let count = finishing[id] else { return }
    finishing[id] = count > 1 ? count - 1 : nil
  }

  /// Running downloads, for the Dock icon, the menu bar and the Live Activity.
  var activeItems: [ActiveTransfers.Item] {
    downloads.filter { $0.state.isRunning }.map {
      .init(id: $0.id, name: $0.name, direction: .download, progress: $0.status.progress, rate: $0.status.speed, goal: Double($0.status.size ?? 0))
    }
  }

  func download(_ id: String) -> WebDownload? { downloads.first { $0.id == id } }

  /// What a paired server has, in the copy that shows it (ServerMirror+Web.swift). This device's own store never gets it.
  func show(server downloads: [WebDownload], waiting: WaitReason?, hasLoaded: Bool) {
    if self.downloads != downloads { self.downloads = downloads }
    if self.waiting != waiting { self.waiting = waiting }
    if self.hasLoaded != hasLoaded { self.hasLoaded = hasLoaded }
  }

  // MARK: Following the engine

  private func apply(_ event: DownloadEvent) {
    guard !isShowingSamples else { return }
    switch event {
    case .changed(let status):
      let id = status.id.rawValue
      let before = statuses[status.id]
      statuses[status.id] = status
      if notes[id] == nil { notes[id] = WebDownloadNote(id: id) }
      if status.state == .done, let before, before.state != .done, notes[id]?.isSettled == false { finished(status) }
      if status.state == .failed, before != nil, before?.state != .failed, let download = makeDownload(status) {
        onFailure?(download, status.message ?? String(localized: "The download was stopped."))
      }
      // A download the person started again while everything was held back isn't held anymore once it moves.
      if status.state.isRunning, waiting == nil, notes[id]?.isHeld == true { notes[id]?.isHeld = false }
    case .removed(let id):
      statuses[id] = nil
    }
    publish()
  }

  private func finished(_ status: DownloadStatus) {
    let id = status.id.rawValue
    change(id) { note in
      note.isSettled = true
      if note.cloud != nil { note.cloudFile = places.arrival(of: id) ?? note.cloudFile }
    }
    guard let download = makeDownload(statuses[status.id] ?? status) else { return }
    beginFinishing(id)
    Task {
      defer { endFinishing(id) }
      // Out of the folder for unfinished downloads, and named by the category's pattern, before anyone is told.
      let placed = await placeFinished(download)
      onCompletion?(placed)
      await afterwards(placed)
    }
  }

  /// What the download's category does once it's done: unpack, copy to the cloud, tell the person, run a Shortcut.
  private func afterwards(_ download: WebDownload) async {
    guard let category = settings.categories.category(download.note.category), !category.afterwards.isEmpty else { return }
    let actions = category.afterwards
    let file = download.fileURL
    // What placing the file said comes first.
    var results = download.note.results, problems = download.note.problems
    if let unpack = actions.unpack, let file, case .archive(let format) = Unpacker.kind(of: file.lastPathComponent) {
      let parent: URL =
        switch unpack {
        case .besideArchive: file.deletingLastPathComponent()
        case .folder(let path): URL(filePath: path, directoryHint: .isDirectory)
        }
      let work = unpackingFolder.appending(path: UUID().uuidString, directoryHint: .isDirectory)
      let name = Self.stem(of: file.lastPathComponent)
      do {
        try FileManager.default.createDirectory(at: unpackingFolder, withIntermediateDirectories: true)
        let result = try await Task.detached { try Unpacker.unpack(file, as: format, into: parent, named: name, work: work) }.value
        results.append(String(localized: "Unpacked into “\(URL(filePath: result.folder).lastPathComponent)”."))
      } catch {
        try? FileManager.default.removeItem(at: work)
        problems.append(error.localizedDescription)
      }
    }
    if let text = actions.copyToCloud, let location = CloudLocation(text: text) {
      if let file, let uploads = store?.uploads {
        uploads.add([file], to: location)
        results.append(String(localized: "Copying to the cloud…"))
      } else if file == nil {
        problems.append(String(localized: "This file went straight to the cloud, so there’s nothing on this device to copy."))
      }
    }
    change(download.id) { note in
      note.results = results
      note.problems = problems
    }
    publish()
    let done = self.download(download.id) ?? download
    if let name = actions.automation, !name.isEmpty, onAutomation?(name, done) == false { automations.append((name, done)) }
    if actions.notifies {
      let summary = (results + problems).joined(separator: " ")
      onNotify?(String(localized: "“\(download.name)” Is Ready"), summary.isEmpty ? download.name : summary, download.id)
    }
  }

  /// A file's name without its archive ending, for the folder it's unpacked into: "Film.tar.gz" becomes "Film".
  nonisolated static func stem(of name: String) -> String {
    let lower = name.lowercased()
    for ending in [".tar.gz", ".tar.xz"] where lower.hasSuffix(ending) { return String(name.dropLast(ending.count)) }
    guard let dot = name.lastIndex(of: "."), dot != name.startIndex else { return name }
    return String(name[..<dot])
  }

  func makeDownload(_ status: DownloadStatus) -> WebDownload? {
    let note = notes[status.id.rawValue] ?? WebDownloadNote(id: status.id.rawValue)
    return WebDownload(status: status, note: note, waiting: note.isHeld ? waiting : nil)
  }

  func publish() {
    let ordered = statuses.values.sorted { $0.queuePosition != $1.queuePosition ? $0.queuePosition < $1.queuePosition : $0.added < $1.added }
    let new = ordered.compactMap(makeDownload)
    if new != downloads { downloads = new }
    onChange?()
  }

  func change(_ id: String, _ edit: (inout WebDownloadNote) -> Void) {
    var note = notes[id] ?? WebDownloadNote(id: id)
    let before = note
    edit(&note)
    guard note != before else { return }
    notes[id] = note
    save()
  }

  private func forget(_ id: String) {
    statuses[DownloadID(id)] = nil
    notes[id] = nil
    counted[id] = nil
    pages.note(nil, for: id)
    places.forget(id)
    if signIns.set(nil, for: id) { saveSignIns() }
    save()
    publish()
  }

  // MARK: The queue

  /// Follows what holds back every transfer, which the engine decides with the queue's conditions and time plans: web
  /// downloads wait with the torrents and go on afterwards. Also follows how many may run at once.
  private func followQueue() {
    guard let store, !isShowingSamples else { return }
    let (reason, limit) = withObservationTracking {
      // This device's own, also while a paired server's transfers are shown, and only when it changes.
      (store.deviceWaitReason, settings.maxActiveDownloads)
    } onChange: { [weak self] in
      Task { @MainActor [weak self] in self?.followQueue() }
    }
    let engine = engine
    Task { await engine.setActiveDownloads(Self.activeLimit(limit)) }
    guard !store.isShowingSamples else { return }
    // The queue's own turns are for torrents: web downloads take turns among themselves.
    var holding = reason
    if case .queue? = holding { holding = nil }
    hold(holding)
  }

  private func hold(_ reason: WaitReason?) {
    if waiting != reason { waiting = reason }
    // The system's downloads can't be held back by the queue's conditions, so what it has comes back here and waits.
    if reason != nil { for download in downloads where download.note.isWithSystem { stopSystem(download.id) } }
    let held = Set(notes.values.filter(\.isHeld).map { DownloadID($0.id) })
    let ordered = statuses.values.sorted { $0.queuePosition < $1.queuePosition }.map { (id: $0.id, state: $0.state) }
    let decision = DownloadHolding.decide(ordered, held: held, isHeldBack: reason != nil)
    for id in notes.keys {
      let isHeld = decision.held.contains(DownloadID(id))
      if notes[id]?.isHeld != isHeld { notes[id]?.isHeld = isHeld }
    }
    let engine = engine
    if !decision.pause.isEmpty || !decision.resume.isEmpty {
      Task {
        for id in decision.pause { await engine.pause(id) }
        for id in decision.resume { await engine.resume(id) }
      }
    }
    save()
    publish()
  }

  /// The number of downloads that run at once: the queue's for downloads, a few where it has none.
  nonisolated static func activeLimit(_ setting: Int) -> Int { setting <= 0 ? 8 : min(setting, 16) }

  /// Hands what web downloads received since the last time to the engine, which counts it while the device uses mobile
  /// data. What a service loaded by itself never passed through this device.
  private func countTraffic() {
    guard !isShowingSamples, let store else { return }
    var bytes: Int64 = 0
    var now: [String: Int64] = [:]
    for download in downloads {
      let received = download.status.received
      now[download.id] = received
      let isFetchedByService = download.note.letsServiceFetch && download.status.connections.isEmpty
      if let last = counted[download.id], !isFetchedByService { bytes += max(received - last, 0) }
    }
    counted = now
    guard bytes > 0 else { return }
    let session = store.session
    Task { await session.noteOtherTraffic(bytes) }
  }

  // MARK: Cloud connections

  /// The connections' names and kinds, for showing places and choosing the way into them.
  private func followAccounts() {
    let accounts = withObservationTracking { cloud.accounts } onChange: { [weak self] in
      Task { @MainActor [weak self] in self?.followAccounts() }
    }
    places.update(accounts)
  }

  // MARK: Saving

  func save() {
    guard !isShowingSamples, isStarted else { return }
    SavedList.save(notes.isEmpty ? nil : notes.values.sorted { $0.id < $1.id }, to: notesURL)
  }

  /// One after another, off the main thread, so that an older save never lands after a newer one.
  func saveSignIns() {
    guard !isShowingSamples else { return }
    let previous = saving, signIns = signIns
    saving = Task {
      await previous?.value
      await signIns.save()
    }
  }

  #if !os(macOS)
  /// iOS may stop the app at any time once it's in the background.
  func persist() { save() }
  #endif

  /// An address from what the person typed or pasted, with "https://" where it was left out.
  nonisolated static func address(_ text: String) -> URL? {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, trimmed.utf8.count <= 8_192, !trimmed.contains(where: \.isWhitespace) else { return nil }
    let full = trimmed.contains("://") || trimmed.lowercased().hasPrefix("magnet:") ? trimmed : "https://" + trimmed
    guard let url = URL(string: full), let scheme = url.scheme?.lowercased() else { return nil }
    return scheme == "magnet" || !(url.host() ?? "").isEmpty ? url : nil
  }

  #if DEBUG
  /// Sample data for interface review: nothing is downloaded.
  func showSamples() {
    isShowingSamples = true
    let folder = FolderAccess.defaultDownloadsFolder
    func sample(
      _ name: String, _ address: String, _ state: DownloadState, size: Int64?, received: Int64, speed: Double = 0, connections: Int = 0,
      check: DownloadCheck = DownloadCheck(), error: DownloadError? = nil, position: Int
    ) -> DownloadStatus {
      let url = URL(string: address) ?? folder
      let lanes = (0..<connections).map { DownloadConnection(id: $0, host: url.host() ?? "", speed: speed / Double(max(connections, 1)), transport: "h2") }
      return DownloadStatus(
        id: DownloadID("sample-\(position)"), url: url, name: name, state: state, size: size, received: received, speed: speed,
        timeLeft: speed > 0 ? size.map { Double($0 - received) / speed } : nil, connections: lanes,
        file: folder.appending(path: name), destination: .folder(folder), check: check, error: error, added: .now.addingTimeInterval(Double(-600 * position)),
        finished: state == .done ? .now : nil, queuePosition: position)
    }
    let samples = [
      sample(
        "debian-13.0.0-arm64-DVD-1.iso", "https://cdimage.debian.org/debian-cd/current/arm64/iso-dvd/debian-13.0.0-arm64-DVD-1.iso", .downloading,
        size: 3_998_000_000, received: 2_310_000_000, speed: 38_500_000, connections: 6, position: 0),
      sample("blender-4.5.0-macos-arm64.dmg", "https://download.blender.org/release/Blender4.5/blender-4.5.0-macos-arm64.dmg", .queued, size: 412_000_000, received: 0, position: 1),
      sample(
        "Sintel.2010.4k.mkv", "https://download.blender.org/durian/movies/Sintel.2010.4k.mkv", .done, size: 4_520_000_000, received: 4_520_000_000,
        check: DownloadCheck(.matched, algorithm: .sha256, origin: .checksumFile), position: 2),
      sample("report-2025.pdf", "https://example.org/files/report-2025.pdf", .failed, size: nil, received: 0, error: .needsSignIn(host: "example.org"), position: 3),
    ]
    statuses = Dictionary(uniqueKeysWithValues: samples.map { ($0.id, $0) })
    notes = Dictionary(uniqueKeysWithValues: samples.map { ($0.id.rawValue, WebDownloadNote(id: $0.id.rawValue)) })
    hasLoaded = true
    publish()
  }
  #endif
}

/// What can go wrong with what the person gave when adding.
enum WebDownloadProblem: LocalizedError {
  case unreadableChecksum

  var errorDescription: String? {
    switch self {
    case .unreadableChecksum: String(localized: "That checksum can’t be read. Paste a SHA-256 or SHA-512 checksum in hexadecimal or Base64.")
    }
  }
}

extension DownloadDestination {
  /// The folder on this device, if that's where it goes.
  var folder: URL? { if case .folder(let url) = self { url } else { nil } }
}
