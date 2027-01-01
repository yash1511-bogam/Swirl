import CloudStorage
import DownloadKit
import Foundation
import RemoteKit
import RemoteModel
import TorrentEngine

/// What a paired server says about one of its web downloads in its own words, which this device shows as they are: the check,
/// the warnings, and where its file is there, which this device can't open.
struct ServerWords: Equatable {
  var checkMessage: String?
  var checkLine: String?
  var warnings: [String] = []
  /// The file's path on the server, only ever shown.
  var path: String?
}

extension WebDownload {
  /// What its check found, in a few words: the server's for a server's download, this device's otherwise.
  var checkLine: String? {
    if let words { return words.checkLine }
    return status.check.line
  }

  /// The same in a sentence.
  var checkMessage: String? {
    if let words { return words.checkMessage }
    return status.check.message
  }

  var warningMessages: [String] { words?.warnings ?? status.warnings.map(\.message) }

  /// A finished file, here, in the cloud or on a server, which removing can keep.
  var hasFinishedFile: Bool { state == .done && (fileURL != nil || note.cloudFile != nil || words?.path != nil) }
}

/// A paired server's web downloads, in a copy of this device's own store that Downloads shows while the server is,
/// next to ServerMirror's video and audio. The copy never starts its own work and keeps nothing: every action goes to the
/// server as the Android bridge's method (`web.*`, Docs/MOBILE.md), shows at once, and is taken back when the server refuses. What
/// a link is, the server decides (`web.inspect`). A page whose files wait to be chosen is read there (`web.pageLinks`) and offered
/// on this device's screen, since the server's own offer is its own screen's, and its files are added there by kind
/// (`web.addPage`). A folder is one on the server, which takes only those it lets devices name.
@MainActor
final class ServerMirrorWeb {
  let link: ServerLink
  /// The copy that the screens show.
  let web: WebDownloadStore
  private weak var store: TorrentStore?
  /// The copy of the server's cloud connections, the only ones its downloads can go to.
  private weak var cloud: CloudStore?
  /// The server's state as it came, so that one that didn't change isn't read again.
  private var applied: JSONValue?
  /// What the server's state says, before this device's changes.
  private var server = Shown()
  private var changes: [Change] = []
  private var nextChange = 1
  /// Once the copies end, a late answer changes nothing.
  private var isEnded = false

  struct Shown {
    var downloads: [WebDownload] = []
    var waiting: WaitReason?
    var hasLoaded = false
  }

  private struct Change {
    let id: Int
    let apply: (inout Shown) -> Void
    let made: Date
    var confirmed: Date?
  }

  /// The most bytes of addresses in one `web.add`, well below what a message to a server may have.
  static let addressesPerCall = 1 << 20

  /// - Parameter folder: The mirror's own folder, emptied when it ends.
  init(link: ServerLink, store: TorrentStore, cloud: CloudStore, folder: URL) {
    self.link = link
    self.store = store
    self.cloud = cloud
    web = WebDownloadStore(store: store, cloud: cloud, folder: folder.appending(path: "Web Downloads", directoryHint: .isDirectory))
    web.server = self
    // While the server is shown, the cloud screens show its connections, where its downloads to the cloud are.
    web.onRevealCloud = store.web?.onRevealCloud
    // The same screens show a page's files to choose from, once they've appeared for this device's own.
    web.showsPageOffers = store.web?.showsPageOffers ?? false
  }

  func end() { isEnded = true }

  // MARK: The state

  /// Puts in the server's newest state. One that can't be read leaves the last one shown.
  func take(_ states: [String: JSONValue]) {
    guard !isEnded else { return }
    let dropped = settle()
    if let value = states["web"], value != applied {
      applied = value
      if let decoded = try? RemoteStates.web(value) {
        server = Shown(downloads: decoded.downloads.map { Self.download($0) }, waiting: decoded.waiting, hasLoaded: decoded.hasLoaded)
        return publish()
      }
    }
    if dropped { publish() }
  }

  /// Shows the server's state with this device's changes on top.
  private func publish() {
    var shown = server
    for change in changes { change.apply(&shown) }
    web.show(server: shown.downloads, waiting: shown.waiting, hasLoaded: shown.hasLoaded)
  }

  /// Drops the changes that the server confirmed a while ago, and those that never got an answer. Whether any went.
  private func settle() -> Bool {
    let now = Date(), before = changes.count
    changes.removeAll { change in
      guard let confirmed = change.confirmed else { return now.timeIntervalSince(change.made) >= PendingChanges.patience }
      return now.timeIntervalSince(confirmed) >= PendingChanges.grace
    }
    return changes.count != before
  }

  // MARK: Calls

  /// Calls one of the bridge's methods there, with a change that shows at once and goes again if the server refuses.
  @discardableResult
  private func call(_ method: String, _ arguments: [String: JSONValue] = [:], _ change: ((inout Shown) -> Void)? = nil) async throws -> JSONValue {
    let number = change.map { add($0) }
    do {
      let answer = try await link.call(method, .object(arguments))
      if let number { confirm(number) }
      return answer
    } catch {
      if let number { drop(number) }
      throw Self.said(error)
    }
  }

  /// The same, for what the screens don't wait for: what went wrong is said.
  private func perform(_ method: String, _ arguments: [String: JSONValue] = [:], _ change: ((inout Shown) -> Void)? = nil) {
    let number = change.map { add($0) }
    Task {
      do {
        try await link.call(method, .object(arguments))
        if let number { confirm(number) }
      } catch {
        if let number { drop(number) }
        link.report(Self.said(error))
      }
    }
  }

  private func add(_ change: @escaping (inout Shown) -> Void) -> Int {
    let id = nextChange
    nextChange += 1
    changes.append(Change(id: id, apply: change, made: Date()))
    publish()
    return id
  }

  private func confirm(_ id: Int) {
    guard let index = changes.firstIndex(where: { $0.id == id }) else { return }
    changes[index].confirmed = Date()
  }

  private func drop(_ id: Int) {
    guard let index = changes.firstIndex(where: { $0.id == id }) else { return }
    changes.remove(at: index)
    guard !isEnded else { return }
    publish()
  }

  /// A server that doesn't know web downloads from afar has an older version of Swirl.
  private static func said(_ error: any Error) -> any Error {
    if case .unknownMethod? = error as? RemoteError { return ServerLinkError.olderServer }
    if error is RemoteDecodingError { return ServerLinkError.unreadable }
    return error
  }

  // MARK: What a link is

  // RemoteKit has a `LinkFacts` of its own, about a TLS connection: these are DownloadKit's, about a link.
  func inspect(_ text: String, typedByPerson: Bool, signIn: DownloadSignIn?) async -> DownloadKit.LinkFacts? {
    guard let url = WebDownloadStore.address(text) else { return nil }
    if url.scheme?.lowercased() == "magnet" { return DownloadKit.LinkFacts(kind: .magnet, url: url, isConfirmed: true) }
    var arguments = Self.arguments(signIn)
    arguments["url"] = .string(url.absoluteString)
    if typedByPerson, link.allows("web.inspect", ["typed": true]) { arguments["typed"] = .bool(true) }
    do {
      return Self.facts(try RemoteStates.linkFacts(try await call("web.inspect", arguments)))
    } catch {
      // Then its kind is guessed from the address, and the server's words say why.
      return DownloadKit.LinkFacts(
        kind: .file, alternatives: [.videoPage], url: url, name: DownloadKit.LinkFacts.likelyName(of: url), isConfirmed: false,
        problem: .destination(reason: Self.said(error).localizedDescription))
    }
  }

  /// The files a page links to, read on the server.
  func pageLinks(_ text: String, signIn: DownloadSignIn?, typedByPerson: Bool) async throws -> PageLinks {
    guard let url = WebDownloadStore.address(text) else { throw DownloadError.notWebAddress }
    var arguments = Self.arguments(signIn)
    arguments["url"] = .string(url.absoluteString)
    if typedByPerson, link.allows("web.pageLinks", ["typed": true]) { arguments["typed"] = .bool(true) }
    let answer = try await call("web.pageLinks", arguments)
    do {
      let found = try RemoteStates.pageLinks(answer).values
      // A kind that a later version knows is left out: nobody here could choose it.
      return PageLinks(links: found.compactMap { one in ContentKind(rawValue: one.kind).map { PageLinks.Link(url: one.url, name: one.name, text: one.text, kind: $0) } })
    } catch {
      throw ServerLinkError.unreadable
    }
  }

  /// Offers the files a page links to on this device's screen, or hands the page to the media downloader, which goes to the
  /// server too, when it links to none or no screen shows offers.
  func offerPage(_ page: URL, options: WebDownloadOptions, showsOffers: Bool) async {
    guard showsOffers, let links = try? await pageLinks(page.absoluteString, signIn: options.signIn, typedByPerson: options.typedByPerson), !links.links.isEmpty
    else {
      store?.downloadMedia(from: page.absoluteString)
      return
    }
    web.pageOffer = PageOffer(page: page, links: links, options: options)
  }

  // MARK: Adding

  /// Adds a download there for each address, in as many calls as their length needs. Magnet links go to the server's torrents.
  func add(_ links: [URL], options: WebDownloadOptions) async throws -> [String] {
    let batch = LinkBatch(links: links)
    if !batch.magnets.isEmpty { store?.addMagnet(batch.magnets.map(\.absoluteString).joined(separator: "\n")) }
    guard !batch.others.isEmpty else { return [] }
    var arguments = self.arguments(options, for: "web.add")
    // A name, checksum and mirrors are only ever for one file.
    if batch.others.count > 1 { arguments = arguments.filter { !["name", "checksum", "mirrors"].contains($0.key) } }
    var ids: [String] = []
    for part in Self.parts(batch.others) {
      arguments["urls"] = .array(part.map { .string($0.absoluteString) })
      ids += RemoteStates.addedIDs(try await call("web.add", arguments))
    }
    return ids
  }

  func addMetalink(_ url: URL, options: WebDownloadOptions, names: Set<String>?) async throws -> [String] {
    var arguments = self.arguments(options, for: "web.addMetalink")
    arguments["url"] = .string(url.absoluteString)
    if let names { arguments["names"] = .array(names.sorted().map { .string($0) }) }
    return RemoteStates.addedIDs(try await call("web.addMetalink", arguments))
  }

  /// The server reads the page again and adds its files of these kinds, with the page as where they came from.
  func add(page: PageLinks, from address: URL, kinds: Set<ContentKind>, options: WebDownloadOptions) async throws -> [String] {
    guard !kinds.isEmpty, !page.links(of: kinds).isEmpty else { return [] }
    var arguments = self.arguments(options, for: "web.addPage").filter { !["name", "checksum", "mirrors"].contains($0.key) }
    arguments["url"] = .string(address.absoluteString)
    arguments["kinds"] = .array(kinds.map(\.rawValue).sorted().map { .string($0) })
    return RemoteStates.addedIDs(try await call("web.addPage", arguments))
  }

  /// What the add sheet chose, as the bridge's `web.add` takes it. A folder is one on the server, which checks it; a place in the
  /// cloud is one of the server's connections. A typed address only goes as typed with the right to manage, since only then may
  /// the server visit its own network for this device.
  private func arguments(_ options: WebDownloadOptions, for method: String) -> [String: JSONValue] {
    var arguments = Self.arguments(options.signIn)
    switch options.location {
    case .folder(let url)?: arguments["save"] = ["folder": .string(url.path)]
    case .cloud(let place)? where cloud?.account(place.account) != nil:
      arguments["save"] = ["cloud": ["account": .string(place.account.uuidString), "path": .string(place.path)]]
    default: break
    }
    if let category = options.category { arguments["category"] = .string(category) }
    if let name = options.name, !name.isEmpty { arguments["name"] = .string(name) }
    if let checksum = options.checksum, !checksum.allSatisfy(\.isWhitespace) { arguments["checksum"] = .string(checksum) }
    if !options.mirrors.isEmpty { arguments["mirrors"] = .array(options.mirrors.map { .string($0) }) }
    if let connections = options.connections { arguments["connections"] = .integer(Int64(connections)) }
    if let limit = options.speedLimit { arguments["speedLimit"] = .integer(Int64(limit)) }
    if options.letsServiceFetch { arguments["serviceFetches"] = .bool(true) }
    if let paused = options.startsPaused { arguments["paused"] = .bool(paused) }
    if let page = options.page { arguments["page"] = .string(page.absoluteString) }
    if options.typedByPerson, link.allows(method, ["typed": true]) { arguments["typed"] = .bool(true) }
    return arguments
  }

  /// A name and password, cookies and headers, which the server keeps in its encrypted store and sends only to their own site.
  private static func arguments(_ signIn: DownloadSignIn?) -> [String: JSONValue] {
    guard let signIn, !signIn.isEmpty else { return [:] }
    var arguments: [String: JSONValue] = [:]
    if let user = signIn.user, !user.isEmpty { arguments["user"] = .string(user) }
    if let password = signIn.password, !password.isEmpty { arguments["password"] = .string(password) }
    if let cookies = signIn.cookies, !cookies.isEmpty { arguments["cookies"] = .string(cookies) }
    if !signIn.headers.isEmpty { arguments["headers"] = .object(signIn.headers.mapValues { .string($0) }) }
    return arguments
  }

  /// Addresses in groups that each fit into one call.
  private static func parts(_ links: [URL]) -> [[URL]] {
    var parts: [[URL]] = [], part: [URL] = [], bytes = 0
    for link in links {
      let size = link.absoluteString.utf8.count + 8
      if !part.isEmpty, bytes + size > addressesPerCall {
        parts.append(part)
        part = []
        bytes = 0
      }
      part.append(link)
      bytes += size
    }
    if !part.isEmpty { parts.append(part) }
    return parts
  }

  // MARK: Actions

  func pause(_ id: String) {
    perform("web.pause", ["id": .string(id)]) { shown in
      Self.change(id, in: &shown) { download in
        guard download.canPause || download.note.isHeld else { return }
        download.status.state = .paused
        download.status.speed = 0
        download.note.isHeld = false
      }
    }
  }

  func resume(_ id: String) { goOn("web.resume", id) }
  func retry(_ id: String) { goOn("web.retry", id) }

  private func goOn(_ method: String, _ id: String) {
    perform(method, ["id": .string(id)]) { shown in
      Self.change(id, in: &shown) { download in
        guard download.canResume else { return }
        download.status.state = .queued
        download.status.error = nil
      }
    }
  }

  func startOver(_ id: String) {
    perform("web.startOver", ["id": .string(id)]) { shown in
      Self.change(id, in: &shown) { download in
        download.status.state = .queued
        download.status.received = 0
        download.status.error = nil
      }
    }
  }

  func pauseAll() {
    perform("web.pauseAll") { shown in
      for index in shown.downloads.indices where shown.downloads[index].canPause || shown.downloads[index].note.isHeld {
        shown.downloads[index].status.state = .paused
        shown.downloads[index].status.speed = 0
        shown.downloads[index].note.isHeld = false
      }
    }
  }

  func resumeAll() {
    perform("web.resumeAll") { shown in
      for index in shown.downloads.indices where shown.downloads[index].canResume { shown.downloads[index].status.state = .queued }
    }
  }

  /// Removing one there needs the right to manage, since one that isn't finished takes what it loaded with it.
  func remove(_ id: String, deletingFile: Bool) async throws {
    try await call("web.remove", ["id": .string(id), "deleteFile": .bool(deletingFile)]) { $0.downloads.removeAll { $0.id == id } }
  }

  func removeFinished() {
    perform("web.removeFinished") { $0.downloads.removeAll { $0.state == .done } }
  }

  func move(_ id: String, to position: Int) {
    perform("web.move", ["id": .string(id), "to": .integer(Int64(position))]) { shown in
      guard let from = shown.downloads.firstIndex(where: { $0.id == id }) else { return }
      let download = shown.downloads.remove(at: from)
      shown.downloads.insert(download, at: min(max(position, 0), shown.downloads.count))
    }
  }

  /// A limit of its own there, shown at once, which the download's state then has (`speedLimit`).
  func setSpeedLimit(_ bytesPerSecond: Int?, for id: String) {
    // Nothing or less is none, as the server takes it.
    let limit = bytesPerSecond.flatMap { $0 > 0 ? $0 : nil }
    var arguments: [String: JSONValue] = ["id": .string(id)]
    if let limit { arguments["limit"] = .integer(Int64(limit)) }
    perform("web.setSpeedLimit", arguments) { shown in Self.change(id, in: &shown) { $0.status.speedLimit = limit } }
  }

  func addChecksum(_ text: String, to id: String) async throws {
    try await call("web.addChecksum", ["id": .string(id), "checksum": .string(text)])
  }

  /// The server keeps it in its encrypted store and never sends it back. One that waited for it goes on there.
  func setSignIn(_ signIn: DownloadSignIn?, for id: String) {
    var arguments = Self.arguments(signIn)
    arguments["id"] = .string(id)
    let hasSignIn = signIn.map { !$0.isEmpty } ?? false
    perform("web.setSignIn", arguments) { shown in
      Self.change(id, in: &shown) { download in
        download.note.hasSignIn = hasSignIn
        if hasSignIn, download.asksForSignIn {
          download.status.state = .queued
          download.status.error = nil
        }
      }
    }
  }

  func addMirror(_ url: URL, to id: String) async throws {
    try await call("web.addMirror", ["id": .string(id), "url": .string(url.absoluteString)])
  }

  /// The server asks the new address and keeps it only for the same file. A typed one only goes as typed with the right to
  /// manage, as for `web.add`.
  func replaceLink(_ url: URL, of id: String, typedByPerson: Bool) async throws {
    var arguments: [String: JSONValue] = ["id": .string(id), "url": .string(url.absoluteString)]
    if typedByPerson, link.allows("web.replaceLink", ["typed": true]) { arguments["typed"] = .bool(true) }
    try await call("web.replaceLink", arguments)
  }

  /// One in the cloud is shown there, where the cloud screens show the server's connections. A file on the server can't be.
  func reveal(_ id: String) -> Bool {
    guard let download = web.download(id) else { return false }
    if let location = download.cloudLocation, let show = web.onRevealCloud {
      show(download.state == .done && download.note.cloudFile != nil ? CloudLocation(account: location.account, path: CloudPath.parent(location.path)) : location)
    } else {
      link.report(ServerLinkError.filesThere)
    }
    return true
  }

  /// Opening a file: it's on the server.
  func notHere(_ id: String) {
    guard web.download(id) != nil else { return }
    link.report(ServerLinkError.filesThere)
  }

  private static func change(_ id: String, in shown: inout Shown, _ edit: (inout WebDownload) -> Void) {
    guard let index = shown.downloads.firstIndex(where: { $0.id == id }) else { return }
    edit(&shown.downloads[index])
  }

  // MARK: Reading

  /// What a link is, as the server found out.
  static func facts(_ answer: RemoteStates.LinkAnswer) -> DownloadKit.LinkFacts {
    // A kind that a later version found is taken as a file, which it can always be downloaded as.
    DownloadKit.LinkFacts(
      kind: DownloadKit.LinkFacts.Kind(rawValue: answer.kind) ?? .file,
      alternatives: answer.alternatives.compactMap(DownloadKit.LinkFacts.Kind.init(rawValue:)), url: answer.url,
      name: answer.name, type: answer.type, size: answer.size, canContinue: answer.canContinue, isConfirmed: answer.isConfirmed,
      problem: answer.problem.map { .destination(reason: $0) })
  }

  /// One of the server's web downloads in the form this device shows its own, with the server's words. Its file is the server's,
  /// which nothing here opens: it's shown by its folder there, as text.
  static func download(_ d: RemoteStates.WebDownload) -> WebDownload {
    // A state that a later version has is shown as paused, which can be resumed there.
    let state = DownloadState(rawValue: d.state) ?? .paused
    let host = d.url.host(percentEncoded: false) ?? ""
    let error: DownloadError? =
      d.asksForSignIn ? (d.hasSignIn ? .signInRefused(host: host) : .needsSignIn(host: host)) : d.error.map { .destination(reason: $0) }
    let lanes = d.lanes.enumerated().map { index, lane in
      DownloadConnection(id: index, host: lane.host, speed: lane.speed, position: lane.position, end: lane.end, transport: lane.transport)
    }
    let sources = d.sources.map { source in
      DownloadSourceStatus(
        host: source.host, state: DownloadSourceStatus.State(rawValue: source.state) ?? .unused, connections: source.connections, speed: source.speed,
        received: source.received, errors: source.errors, problem: source.problem.map { .destination(reason: $0) },
        validator: source.etag == nil && source.lastModified == nil ? nil : DownloadValidator(etag: source.etag, lastModified: source.lastModified))
    }
    let cloud = d.cloudAccount.map { CloudLocation(account: $0, path: d.cloudPath ?? "") }
    // The folder it's in on the server, where that's known, which the details show as text.
    let destination: DownloadDestination =
      if cloud == nil, let path = d.path { .folder(URL(filePath: path).deletingLastPathComponent()) } else { .stream(d.id) }
    let status = DownloadStatus(
      id: DownloadID(d.id), url: d.url, name: d.name.isEmpty ? DownloadKit.LinkFacts.likelyName(of: d.url) : d.name, state: state, size: d.size, received: d.received,
      speed: d.speed, timeLeft: d.timeLeft, connections: lanes, sources: sources, checked: d.checked, canContinue: d.canContinue, file: nil, place: d.place,
      destination: destination, type: d.type, check: DownloadCheck(DownloadCheck.Result(rawValue: d.check) ?? .pending), error: error, notice: d.reason,
      added: d.added, finished: d.finished, queuePosition: d.position, speedLimit: d.speedLimit)
    var note = WebDownloadNote(id: d.id)
    note.category = d.category
    note.cloud = cloud
    note.cloudFile = state == .done ? cloud?.path : nil
    note.hasSignIn = d.hasSignIn
    note.letsServiceFetch = d.serviceFetches
    note.isHeld = d.isHeld
    note.isSettled = state == .done
    note.results = d.results
    note.problems = d.problems
    let words = ServerWords(checkMessage: d.checkMessage, checkLine: d.checkLine, warnings: d.warnings, path: d.path)
    return WebDownload(status: status, note: note, waiting: nil, words: words)
  }
}

extension ServerMirror {
  /// The server's web downloads, which Downloads shows instead of this device's.
  var web: WebDownloadStore { webDownloads.web }
}
