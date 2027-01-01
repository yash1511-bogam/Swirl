import DownloadKit
import Foundation

/// A page that isn't a video page, whose linked files wait to be chosen by kind: "all files linked on this page".
struct PageOffer: Identifiable {
  let id = UUID()
  /// Where the page is, after redirects.
  var page: URL
  var links: PageLinks
  /// What the person chose when adding, which the files get.
  var options: WebDownloadOptions

  /// The kinds there are, with the most common first.
  var kinds: [ContentKind] { links.kinds }
  /// How many files of each kind the page links to.
  func count(of kind: ContentKind) -> Int { links.links.count { $0.kind == kind } }
}

extension WebDownloadStore {
  /// Looks at a page that isn't a video page. The files it links to wait to be chosen by kind (`pageOffer`), or else the media
  /// downloader looks at the page: when it links to no files, can't be read, or no screen shows offers.
  func offerPage(_ facts: LinkFacts, options: WebDownloadOptions) async {
    let page = facts.url
    // A server's copy reads the page there, and the offer stays on this device's screen.
    if let server { return await server.offerPage(page, options: options, showsOffers: showsPageOffers) }
    guard showsPageOffers, let links = try? await inspector.pageLinks(page, signIn: options.signIn, typedByPerson: options.typedByPerson), !links.links.isEmpty
    else {
      store?.downloadMedia(from: page.absoluteString)
      return
    }
    pageOffer = PageOffer(page: page, links: links, options: options)
  }

  /// The same for a page that's given by its address, such as by Android's add sheet. False if it links to no files, so
  /// that the caller can hand it to the media downloader.
  func offerPage(_ link: String, options: WebDownloadOptions = WebDownloadOptions()) async throws -> Bool {
    guard let url = Self.address(link) else { throw DownloadError.notWebAddress }
    let links = try await pageLinks(url.absoluteString, signIn: options.signIn, typedByPerson: options.typedByPerson)
    guard !links.links.isEmpty else { return false }
    pageOffer = PageOffer(page: url, links: links, options: options)
    return true
  }

  /// Adds the files of the chosen kinds that the offered page links to.
  @discardableResult
  func takeOffer(kinds: Set<ContentKind>) async throws -> [String] {
    guard let offer = pageOffer, !kinds.isEmpty else { return [] }
    pageOffer = nil
    return try await add(page: offer.links, from: offer.page, kinds: kinds, options: offer.options)
  }

  /// The media downloader looks at the offered page instead, for a video or song on it.
  func offerToMedia() {
    guard let offer = pageOffer else { return }
    pageOffer = nil
    store?.downloadMedia(from: offer.page.absoluteString)
  }

  func dismissOffer() { pageOffer = nil }

  /// A link that a browser handed over, with the page it was on: it goes where its kind belongs, and the page is said to its
  /// server and looked at for a new link when it expires.
  func open(shared link: String, page: String?) {
    guard let url = Self.address(link) else { return }
    var options = WebDownloadOptions()
    options.page = page.flatMap(Self.address).flatMap { ["http", "https"].contains($0.scheme?.lowercased() ?? "") ? $0 : nil }
    Task { await open(url, options: options) }
  }
}
