import Foundation
import NetworkRoute
import Testing

@testable import DownloadKit

/// What the apps' store decides when people add web downloads: lists and series, a page's files by kind, Metalink files,
/// where a sign-in may go, what a link is taken as, and what waits while everything is held back.
@Suite("Adding web downloads")
struct WebPlanningTests {
  private let folder = DownloadDestination.folder(URL(filePath: "/tmp/Downloads", directoryHint: .isDirectory))

  private func url(_ text: String) throws -> URL { try #require(URL(string: text)) }

  // MARK: Lists and series

  @Test func aListKeepsItsOrderWithoutRepeatsAndMagnetLinksGoApart() throws {
    let batch = LinkBatch(
      text: """
        Here they are: https://a.test/one.zip, https://a.test/two.zip
        magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567&dn=x
        https://a.test/one.zip and ftp://files.test/pub/three.iso.
        """)
    #expect(batch.magnets.count == 1)
    #expect(batch.others.map(\.absoluteString) == ["https://a.test/one.zip", "https://a.test/two.zip", "ftp://files.test/pub/three.iso"])
    let planned = DownloadPlanner.plan(DownloadOrder(links: batch.others + batch.magnets, destination: folder))
    #expect(planned.map { $0.request.url?.absoluteString } == batch.others.map(\.absoluteString))
    #expect(Set(planned.map(\.request.id)).count == 3)
  }

  @Test func aNumberedSeriesBecomesOneDownloadEach() throws {
    let batch = LinkBatch(text: "https://cdn.test/photos/img[001-003].jpg")
    #expect(batch.others.map(\.absoluteString) == ["https://cdn.test/photos/img001.jpg", "https://cdn.test/photos/img002.jpg", "https://cdn.test/photos/img003.jpg"])
    var order = DownloadOrder(links: batch.others, destination: folder)
    order.name = "Holiday.jpg"
    order.digests = [try #require(DownloadDigest(text: String(repeating: "ab", count: 32)))]
    order.mirrors = [try url("https://mirror.test/img001.jpg")]
    order.size = 1_000
    let planned = DownloadPlanner.plan(order)
    #expect(planned.count == 3)
    // A name, a checksum, a size and mirrors belong to one file, so several get none of them.
    #expect(planned.allSatisfy { $0.request.name == nil && $0.request.digests.isEmpty && $0.request.mirrors.count == 1 && $0.request.size == nil })
  }

  @Test func oneFileKeepsItsNameChecksumAndMirrors() throws {
    var order = DownloadOrder(links: [try url("https://a.test/disk.iso")], destination: folder)
    order.name = "  Debian/netinst.iso "
    let digest = try #require(DownloadDigest(text: "sha256:" + String(repeating: "0f", count: 32)))
    order.digests = [digest]
    order.mirrors = [try url("https://user:secret@mirror.test/disk.iso"), try url("https://a.test/disk.iso")]
    order.typedByPerson = true
    order.connections = 99
    let planned = try #require(DownloadPlanner.plan(order).first)
    #expect(planned.request.name == "Debian/netinst.iso")
    #expect(planned.request.digests == [digest])
    // The mirror's address without the name and password in it, which never go to another server.
    #expect(planned.request.mirrors.map(\.url.absoluteString) == ["https://a.test/disk.iso", "https://mirror.test/disk.iso"])
    #expect(planned.request.allowsLocalAddresses)
    #expect(planned.request.connections == 16)
    #expect(planned.signIn == nil)
  }

  @Test func onlyAddressesThatCanBeDownloadedCount() throws {
    let links = [try url("https://a.test/x.zip"), try url("mailto:ann@a.test"), try url("javascript:alert(1)"), try url("file:///etc/passwd"), try url("sftp://nas.test/~/x.mkv")]
    #expect(DownloadPlanner.plan(DownloadOrder(links: links, destination: folder)).compactMap { $0.request.url?.scheme } == ["https", "sftp"])
  }

  // MARK: Sign-ins

  @Test func aSignInOnlyGoesToItsOwnSite() throws {
    let links = try [
      "https://files.test/a.zip", "https://other.test/b.zip", "https://files.test:8443/c.zip", "http://files.test/d.zip", "https://cdn.files.test/e.zip",
      "https://FILES.test/f.zip",
    ].map(url)
    var order = DownloadOrder(links: links, destination: folder)
    order.signIn = DownloadSignIn(user: "ann", password: "pw", cookies: "session=1")
    // Not another host, port or scheme, and not a host below it.
    #expect(DownloadPlanner.plan(order).map { $0.signIn != nil } == [true, false, false, false, false, true])
  }

  @Test func thePageDecidesWhichSiteASignInIsFor() throws {
    var order = DownloadOrder(links: [try url("https://cdn.test/a.zip"), try url("https://site.test/b.zip")], destination: folder)
    order.signIn = DownloadSignIn(cookies: "session=1")
    order.signInSite = try url("https://site.test/downloads/")
    #expect(DownloadPlanner.plan(order).map { $0.signIn != nil } == [false, true])
  }

  @Test func aNameAndPasswordInALinkStayWithThatLinkAndLeaveTheAddress() throws {
    let planned = DownloadPlanner.plan(DownloadOrder(links: [try url("https://ann:pw@files.test/a.zip"), try url("https://files.test/b.zip")], destination: folder))
    #expect(planned[0].request.url?.absoluteString == "https://files.test/a.zip")
    #expect(planned[0].signIn == DownloadSignIn(user: "ann", password: "pw"))
    #expect(planned[1].signIn == nil)
    // What's saved as it is has nothing that signs in.
    let saved = String(decoding: try JSONEncoder().encode(planned[0].request), as: UTF8.self)
    #expect(!saved.contains("pw"))
  }

  @Test func aServiceIsNeverHandedAnAddressThatNeedsASignIn() throws {
    var order = DownloadOrder(links: [try url("https://files.test/a.zip")], destination: .stream("place"))
    order.letsDestinationFetch = true
    #expect(DownloadPlanner.plan(order).first?.request.letsDestinationFetch == true)
    order.signIn = DownloadSignIn(user: "ann", password: "pw")
    #expect(DownloadPlanner.plan(order).first?.request.letsDestinationFetch == false)
  }

  // MARK: Pages and Metalink files

  @Test func aPagesFilesAreChosenByKind() throws {
    let html = """
      <html><body><a href="/files/handbook.pdf">Handbook</a> <a href="notes.pdf">Notes</a> <a href="/files/samples.zip">All</a>
      <a href="/about">About</a> <img src="logo.png"> <a href="magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567">Torrent</a></body></html>
      """
    let page = PageLinks(html: Data(html.utf8), base: try url("https://site.test/docs/"))
    #expect(DownloadPlanner.links(on: page, kinds: [.document]).map(\.absoluteString) == ["https://site.test/files/handbook.pdf", "https://site.test/docs/notes.pdf"])
    let batch = LinkBatch(links: DownloadPlanner.links(on: page, kinds: [.archive, .torrent]))
    #expect(batch.others.map(\.absoluteString) == ["https://site.test/files/samples.zip"])
    #expect(batch.magnets.count == 1)
  }

  @Test func aMetalinkBecomesItsFilesWithTheirMirrorsAndChecksums() throws {
    let xml = """
      <?xml version="1.0" encoding="UTF-8"?>
      <metalink xmlns="urn:ietf:params:xml:ns:metalink">
        <file name="one.iso"><size>1000</size><hash type="sha-256">\(String(repeating: "ab", count: 32))</hash>
          <url priority="1">https://a.test/one.iso</url><url priority="2">https://b.test/one.iso</url></file>
        <file name="two.iso"><url>https://a.test/two.iso</url></file>
      </metalink>
      """
    let metalink = try Metalink(Data(xml.utf8))
    let planned = DownloadPlanner.plan(metalink, into: folder)
    #expect(planned.map(\.request.name) == ["one.iso", "two.iso"])
    #expect(planned[0].request.mirrors.count == 2)
    #expect(planned[0].request.digests.first?.algorithm == .sha256)
    #expect(Set(planned.map(\.request.id)).count == 2)
    #expect(DownloadPlanner.plan(metalink, into: folder, names: ["two.iso"]).map(\.request.name) == ["two.iso"])
  }

  // MARK: What's what

  @Test func thePersonCanOnlyChooseWhatALinkCanBe() throws {
    let facts = LinkFacts(kind: .page, alternatives: [.videoPage, .file], url: try url("https://site.test/watch"), isConfirmed: true)
    #expect(facts.choices == [.page, .videoPage, .file])
    #expect(facts.choosing(.videoPage) == .videoPage)
    #expect(facts.choosing(.torrent) == .page)
    #expect(facts.choosing(nil) == .page)
    #expect(facts.choosing(.file).handler == .webDownloads)
    let magnet = LinkFacts(kind: .magnet, url: try url("magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567"), isConfirmed: true)
    #expect(magnet.choosing(.file) == .magnet)
  }

  @Test func everyKindHasOnePlace() {
    #expect(LinkFacts.Kind.allCases.map(\.handler) == [.torrents, .torrents, .webDownloads, .media, .pageFiles, .webDownloads])
  }

  @Test func linksThatComeTogetherGoWhereTheFirstGoes() throws {
    let two = LinkBatch(text: "https://site.test/a https://site.test/b")
    let page = LinkFacts(kind: .page, url: try url("https://site.test/a"), isConfirmed: true)
    // Files are chosen from one page at a time: several pages go to the media downloader, which looks at each.
    #expect(two.handler(first: page) == .media)
    #expect(LinkBatch(text: "https://site.test/a").handler(first: page) == .pageFiles)
    #expect(two.handler(first: LinkFacts(kind: .file, url: try url("https://site.test/a.zip"), isConfirmed: true)) == .webDownloads)
    #expect(two.handler(first: LinkFacts(kind: .torrent, url: try url("https://site.test/a.torrent"), isConfirmed: true)) == .torrents)
  }

  // MARK: Waiting with everything else

  @Test func everythingWaitsWhileHeldBackAndGoesOnAfterwards() {
    let a = DownloadID("a"), b = DownloadID("b"), c = DownloadID("c"), d = DownloadID("d"), e = DownloadID("e")
    let now: [(id: DownloadID, state: DownloadState)] = [(a, .downloading), (b, .queued), (c, .paused), (d, .checking), (e, .done)]
    let held = DownloadHolding.decide(now, held: [], isHeldBack: true)
    // What only reads this device's disk is left to finish, and what the person paused stays theirs.
    #expect(held.pause == [a, b])
    #expect(held.held == [a, b])
    let paused: [(id: DownloadID, state: DownloadState)] = [(a, .paused), (b, .paused), (c, .paused), (d, .done), (e, .done)]
    #expect(DownloadHolding.decide(paused, held: held.held, isHeldBack: true).pause.isEmpty)
    let after = DownloadHolding.decide(paused, held: held.held, isHeldBack: false)
    #expect(after.resume == [a, b])
    #expect(after.held.isEmpty)
    // One that was removed meanwhile is forgotten.
    #expect(DownloadHolding.decide([(b, .paused)], held: [a, b], isHeldBack: true).held == [b])
  }

  // MARK: The route

  @Test func namesAreLookedUpTheWayTheRouteAllows() async throws {
    let off = RoutedDownloadNetwork(router: NetworkRouter(rules: RouteRules(everything: .off), watchesNetworks: false))
    // Waited for, in the route's own words, which a download shows while it waits.
    await #expect(throws: DownloadError.waitingForRoute(reason: RouteOff.chosen.description)) { _ = try await off.addresses(of: "files.example") }
    // Through the relay, the system only sees an address on this device, which says nothing about the server.
    #expect(!off.connectsDirectly)
  }
}
