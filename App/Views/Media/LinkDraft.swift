import DownloadKit
import Foundation
import Observation

/// What a link field found in pasted or typed text, before anything is added: the links, with numbered series written
/// out; what the first of them is, which its server is asked (`WebDownloadStore.inspect`); what the person takes them as
/// instead; a page's files to choose by kind; and the choices for files. Video and audio go on to the media downloader's
/// lookup, which the composers do as before. The same on the Mac, iPhone and iPad; Android's is `ui/media/WebDraft.kt`.
@Observable
@MainActor
final class LinkDraft {
  /// The first few names and the last of a list or a numbered series, and how many are between them.
  struct Preview: Equatable {
    var names: [String]
    var hidden: Int
    var last: String?
  }

  /// The links in the text: magnet links, and the others with series written out.
  private(set) var batch = LinkBatch(links: [])
  /// What the first link is, once its server answered.
  private(set) var facts: LinkFacts?
  /// What the person takes the links as instead of what was found.
  private(set) var choice: LinkFacts.Kind?
  private(set) var isInspecting = false

  /// The files the page links to, once it was read.
  private(set) var page: PageLinks?
  private(set) var isReadingPage = false
  private(set) var pageProblem: String?
  /// The kinds of the page's files that are chosen.
  var pageKinds: Set<ContentKind> = []

  // What the person chooses for files.
  var name = ""
  /// Other addresses of the same file, one per line.
  var mirrors = ""
  var checksum = ""
  var user = ""
  var password = ""
  var cookies = ""
  /// One per line, as "Name: value".
  var headers = ""
  /// A category's ID, or nil for what its rules say.
  var category: String?
  /// Nil for the category's place, or else the usual one.
  var location: SaveLocation?
  /// Lets a cloud service that loads files from their address itself do so (`ServiceFetchToggle`). It stays with the place.
  var letsServiceFetch = false
  private(set) var isAdding = false
  /// Why adding didn't work.
  var problem: String?

  /// Whether the person typed the one address there is, which may then be on this device or in the same network.
  @ObservationIgnored private var isTyped = false
  @ObservationIgnored private var reading: Task<Void, Never>?
  /// Goes up with every reset, so that answers about links that are gone aren't kept.
  @ObservationIgnored private var generation = 0

  var isStarted: Bool { isInspecting || facts != nil }
  /// What the links are taken as.
  var kind: LinkFacts.Kind? { facts?.choosing(choice) }

  /// Who takes them: several pages go to the media downloader, which looks at each.
  var handler: LinkHandler? {
    guard var facts else { return nil }
    facts.kind = facts.choosing(choice)
    return batch.handler(first: facts)
  }

  /// What the person can take them as. Choosing files by kind is for one page at a time.
  var choices: [LinkFacts.Kind] {
    guard let facts else { return [] }
    return facts.choices.filter { $0 != .page || batch.others.count == 1 }
  }

  var isSingle: Bool { batch.others.count == 1 }

  var preview: Preview {
    let links = batch.others
    guard links.count > 5 else { return Preview(names: links.map(LinkFacts.likelyName(of:)), hidden: 0, last: nil) }
    return Preview(names: links.prefix(3).map(LinkFacts.likelyName(of:)), hidden: links.count - 4, last: LinkFacts.likelyName(of: links[links.count - 1]))
  }

  /// The checksum as typed. Nil while there's none, or it can't be read.
  var digest: DownloadDigest? { DownloadDigest(text: checksum) }
  var isChecksumReadable: Bool { checksum.allSatisfy(\.isWhitespace) || digest != nil }
  var signIn: DownloadSignIn? { DownloadSignIn.typed(user: user, password: password, cookies: cookies, headers: headers) }
  /// The site that a sign-in goes to: the first link's, and the page's for its files.
  var signInHost: String? { (facts?.url ?? batch.others.first)?.host(percentEncoded: false) }
  /// The file's size, where its server said it.
  var size: Int64? { isSingle && kind == .file ? facts?.size : nil }

  /// The page's files of the chosen kinds.
  var pageFiles: [PageLinks.Link] { page?.links(of: pageKinds) ?? [] }
  func count(of kind: ContentKind) -> Int { page?.links.count { $0.kind == kind } ?? 0 }

  var canAdd: Bool {
    guard !isInspecting, !isAdding, let handler else { return false }
    switch handler {
    case .media: return false
    case .torrents: return true
    case .webDownloads: return isChecksumReadable && !batch.others.isEmpty
    case .pageFiles: return !pageFiles.isEmpty
    }
  }

  // MARK: Looking

  /// Looks at what the links in `text` are: magnet links are torrents, a page of a well-known video site goes to the media
  /// downloader at once, and otherwise the first link's server is asked. Returns who takes them, or nil if there are no
  /// links or something else was looked at meanwhile.
  func start(_ batch: LinkBatch, typed: Bool, on web: WebDownloadStore) async -> LinkHandler? {
    reset()
    self.batch = batch
    isTyped = typed && batch.others.count == 1
    guard let first = batch.others.first else {
      guard let magnet = batch.magnets.first else { return nil }
      facts = LinkFacts(kind: .magnet, url: magnet, isConfirmed: true)
      return handler
    }
    if let known = LinkFacts.videoSite(first) {
      facts = known
      return handler
    }
    isInspecting = true
    let started = generation
    let found = await web.inspect(first.absoluteString, typedByPerson: isTyped)
    guard generation == started else { return nil }
    isInspecting = false
    // Whoever asked doesn't wait for the answer anymore, so it's as if nothing had been looked at.
    guard !Task.isCancelled else {
      reset()
      return nil
    }
    facts = found ?? LinkFacts(kind: .file, url: first, isConfirmed: false, problem: .notWebAddress)
    if facts?.kind == .file, let suggested = facts?.name { name = suggested }
    if handler == .pageFiles { readPage(on: web) }
    return handler
  }

  /// Takes the links as something else than what was found. A page is read for its files then.
  func choose(_ kind: LinkFacts.Kind, on web: WebDownloadStore) {
    guard let facts, choices.contains(kind) else { return }
    choice = kind == facts.kind ? nil : kind
    problem = nil
    if handler == .pageFiles { readPage(on: web) }
  }

  /// Reads which files the page links to, once.
  func readPage(on web: WebDownloadStore) {
    guard page == nil, !isReadingPage, let url = facts?.url else { return }
    isReadingPage = true
    pageProblem = nil
    let started = generation, signIn = signIn, typed = isTyped
    reading = Task {
      do {
        let links = try await web.pageLinks(url.absoluteString, signIn: signIn, typedByPerson: typed)
        guard generation == started else { return }
        page = links
        if links.links.isEmpty { pageProblem = String(localized: "This page doesn’t link to any files.") }
      } catch {
        guard generation == started else { return }
        pageProblem = error.localizedDescription
      }
      isReadingPage = false
    }
  }

  /// Forgets the links and what was found about them. The place and the category stay for the next ones; a sign-in doesn't,
  /// since it's for one site.
  func reset() {
    generation += 1
    reading?.cancel()
    batch = LinkBatch(links: [])
    facts = nil
    choice = nil
    isInspecting = false
    isTyped = false
    page = nil
    isReadingPage = false
    pageProblem = nil
    pageKinds = []
    name = ""
    mirrors = ""
    checksum = ""
    user = ""
    password = ""
    cookies = ""
    headers = ""
    problem = nil
  }

  // MARK: Adding

  /// Adds the links the way they're taken. True once they're there; otherwise `problem` says why.
  /// - Parameter location: Nil for the category's place, or else the usual one.
  func add(on web: WebDownloadStore, store: TorrentStore, location: SaveLocation?) async -> Bool {
    guard canAdd, let handler, let facts else { return false }
    isAdding = true
    problem = nil
    defer { isAdding = false }
    var options = WebDownloadOptions()
    options.location = location
    options.category = category
    options.signIn = signIn
    options.typedByPerson = isTyped
    // The store only lets a service that can fetch by itself do so, wherever the place turns out to be.
    options.letsServiceFetch = letsServiceFetch
    do {
      switch handler {
      case .torrents:
        if !batch.magnets.isEmpty { store.addMagnet(batch.magnets.map(\.absoluteString).joined(separator: "\n")) }
        for link in batch.others { _ = await store.downloadTorrent(from: link) }
      case .webDownloads where kind == .metalink && isSingle:
        if !batch.magnets.isEmpty { store.addMagnet(batch.magnets.map(\.absoluteString).joined(separator: "\n")) }
        try await web.addMetalink(facts.url, options: options)
      case .webDownloads:
        if isSingle {
          let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
          options.name = name.isEmpty || name == facts.name ? nil : name
          options.checksum = checksum
          options.mirrors = mirrors.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        }
        try await web.add(batch.magnets + batch.others, options: options, facts: isSingle ? facts : nil)
      case .pageFiles:
        guard let page else { return false }
        try await web.add(page: page, from: facts.url, kinds: pageKinds, options: options)
      case .media:
        return false
      }
      return true
    } catch {
      problem = error.localizedDescription
      return false
    }
  }
}
