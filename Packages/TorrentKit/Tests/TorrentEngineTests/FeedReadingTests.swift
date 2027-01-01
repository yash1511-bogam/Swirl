import Foundation
import Testing
@testable import TorrentEngine

/// Feeds, lists of feeds, dates and sizes as servers send them, damaged ones too, and how politely feeds are asked.
@Suite("Reading feeds")
struct FeedReadingTests {
  static func parse(_ text: String) throws -> FeedDocument { try FeedDocument.parse(Data(text.utf8)) }

  // MARK: Feeds

  @Test func readsRSSWithTorrentFields() throws {
    let document = try Self.parse(
      """
      <?xml version="1.0" encoding="UTF-8"?>
      <rss version="2.0" xmlns:torrent="http://xmlns.ezrss.it/0.1/"><channel>
      <title>Linux &amp; More</title><link>https://example.org/</link><ttl>60</ttl>
      <image><title>Logo</title><url>https://example.org/logo.png</url></image>
      <item>
        <title>Ubuntu 24.04 LTS</title><link>https://example.org/ubuntu</link><guid isPermaLink="false">ubuntu-2404</guid>
        <pubDate>Thu, 25 Apr 2024 12:00:00 +0000</pubDate>
        <enclosure url="https://example.org/ubuntu.torrent" length="6114656256" type="application/x-bittorrent"/>
        <category>Linux</category>
        <torrent:magnetURI>magnet:?xt=urn:btih:3B245504CF5F11BBDBE1201CEA6A6BF45AEE1BC0&dn=ubuntu</torrent:magnetURI>
        <torrent:seeds>120</torrent:seeds><torrent:peers>8</torrent:peers>
      </item>
      </channel></rss>
      """)
    #expect(document.title == "Linux & More")
    #expect(document.homepage == "https://example.org/")
    #expect(document.interval == 3_600)
    let entry = try #require(document.entries.first)
    #expect(entry.title == "Ubuntu 24.04 LTS")
    #expect(entry.link == "https://example.org/ubuntu")
    #expect(entry.torrentURL == "https://example.org/ubuntu.torrent")
    #expect(entry.magnetURI == "magnet:?xt=urn:btih:3B245504CF5F11BBDBE1201CEA6A6BF45AEE1BC0&dn=ubuntu")
    #expect(entry.infoHash == "3b245504cf5f11bbdbe1201cea6a6bf45aee1bc0")
    #expect(entry.size == 6_114_656_256)
    #expect(entry.seeds == 120)
    #expect(entry.peers == 8)
    #expect(entry.categories == ["Linux"])
    #expect(entry.published == Date(timeIntervalSince1970: 1_714_046_400))
  }

  @Test func readsAtom() throws {
    let document = try Self.parse(
      """
      <feed xmlns="http://www.w3.org/2005/Atom"><title>Open Movies</title><link href="https://example.org/" rel="alternate"/>
      <entry><title type="text">Sintel (2010) 1080p</title><id>urn:uuid:1</id><updated>2024-03-15T12:00:00Z</updated>
        <published>2024-03-14T10:30:00+01:00</published><link rel="alternate" href="https://example.org/sintel"/>
        <link rel="enclosure" type="application/x-bittorrent" href="https://example.org/sintel.torrent"/><category term="Films" label="Films"/></entry>
      </feed>
      """)
    #expect(document.title == "Open Movies")
    #expect(document.homepage == "https://example.org/")
    let entry = try #require(document.entries.first)
    #expect(entry.link == "https://example.org/sintel")
    #expect(entry.torrentURL == "https://example.org/sintel.torrent")
    #expect(entry.guid == "urn:uuid:1")
    // When it was published, not when it was changed.
    #expect(entry.published == Date(timeIntervalSince1970: 1_710_408_600))
    #expect(entry.categories == ["Films"])
  }

  @Test func readsTorznab() throws {
    let document = try Self.parse(
      """
      <rss version="2.0" xmlns:torznab="http://torznab.com/schemas/2015/feed"><channel><title>Indexer</title><item>
        <title>Severance.S02E05.1080p.WEB.h264-NTb</title><guid>https://indexer.example/details/42</guid>
        <link>https://indexer.example/dl/42.torrent?apikey=abc&file=x</link><size>2147483648</size><category>5040</category>
        <torznab:attr name="seeders" value="57"/><torznab:attr name="peers" value="70"/>
        <torznab:attr name="infohash" value="0123456789ABCDEF0123456789ABCDEF01234567"/><torznab:attr name="category" value="5000"/>
      </item></channel></rss>
      """)
    let entry = try #require(document.entries.first)
    // The torrent file, and the page as the guid gives it.
    #expect(entry.torrentURL == "https://indexer.example/dl/42.torrent?apikey=abc&file=x")
    #expect(entry.link == "https://indexer.example/details/42")
    #expect(entry.size == 2_147_483_648)
    #expect(entry.seeds == 57)
    #expect(entry.peers == 70)
    #expect(entry.infoHash == "0123456789abcdef0123456789abcdef01234567")
    #expect(entry.categories == ["5040", "TV/HD", "5000", "TV"])
  }

  @Test func readsNyaa() throws {
    let document = try Self.parse(
      """
      <rss xmlns:nyaa="https://nyaa.si/xmlns/nyaa" version="2.0"><channel><title>Nyaa - Home - Torrent File RSS</title><item>
        <title>[SubsPlease] Sousou no Frieren - 28 (1080p) [A1B2C3D4].mkv</title><link>https://nyaa.si/download/1234567.torrent</link>
        <guid isPermaLink="true">https://nyaa.si/view/1234567</guid><pubDate>Fri, 22 Mar 2024 17:01:02 -0000</pubDate>
        <nyaa:seeders>1520</nyaa:seeders><nyaa:leechers>45</nyaa:leechers><nyaa:infoHash>a1b2c3d4e5f60718293a4b5c6d7e8f9012345678</nyaa:infoHash>
        <nyaa:category>Anime - English-translated</nyaa:category><nyaa:size>1.4 GiB</nyaa:size>
      </item></channel></rss>
      """)
    let entry = try #require(document.entries.first)
    #expect(entry.torrentURL == "https://nyaa.si/download/1234567.torrent")
    #expect(entry.link == "https://nyaa.si/view/1234567")
    #expect(entry.size == 1_503_238_554)
    #expect(entry.seeds == 1_520)
    #expect(entry.peers == 45)
    #expect(entry.infoHash == "a1b2c3d4e5f60718293a4b5c6d7e8f9012345678")
  }

  /// Some sites only say it in words.
  @Test func readsSizeAndSeedsFromDescriptions() throws {
    let document = try Self.parse(
      """
      <rss><channel><item><title>Film</title><link>https://example.org/film.torrent</link>
      <description><![CDATA[<p>Size: 1.4 GB | Seeders: 12 | Leechers: 3</p>]]></description></item></channel></rss>
      """)
    let entry = try #require(document.entries.first)
    #expect(entry.size == 1_503_238_554)
    #expect(entry.seeds == 12)
    #expect(entry.peers == 3)
  }

  @Test func feedsSayWhenToComeBack() throws {
    let document = try Self.parse(
      """
      <rss xmlns:sy="http://purl.org/rss/1.0/modules/syndication/"><channel><title>X</title>
      <sy:updatePeriod>hourly</sy:updatePeriod><sy:updateFrequency>2</sy:updateFrequency>
      <skipHours><hour>0</hour><hour>1</hour><hour>24</hour></skipHours><skipDays><day>Saturday</day><day>Sunday</day></skipDays>
      <item><title>A</title><link>https://example.org/a.torrent</link></item></channel></rss>
      """)
    #expect(document.interval == 1_800)
    #expect(document.skipHours == [0, 1])
    #expect(document.skipDays == [1, 7])
    // A week at most, whatever a feed asks.
    #expect(try Self.parse("<rss><channel><ttl>999999</ttl><item><title>A</title><link>https://e.org/a.torrent</link></item></channel></rss>").interval == 7 * 86_400)
  }

  /// Feeds from the wild: bare ampersands, HTML's names for characters, and characters that turn text around.
  @Test func feedsFromTheWildAreRead() throws {
    let document = try Self.parse(
      """
      <rss><channel><item><title>Am&eacute;lie &amp; Nino&nbsp;2001 &copy; Tom & Jerry</title><link>https://example.org/a.torrent?x=1&y=2</link></item>
      <item><title>Evil\u{202E}gnp.exe
         name</title><link>https://example.org/b.torrent</link></item>
      <item><title>No address</title></item>
      <item><title></title><link>https://example.org/c.torrent</link></item></channel></rss>
      """)
    #expect(document.entries.map(\.title) == ["Amélie & Nino 2001 © Tom & Jerry", "Evilgnp.exe name"])
    #expect(document.entries.first?.torrentURL == "https://example.org/a.torrent?x=1&y=2")
  }

  /// UTF-16, in both byte orders, reads like UTF-8: its declaration names an encoding the text no longer has.
  @Test func feedsInUTF16AreRead() throws {
    let text = #"<?xml version="1.0" encoding="UTF-16"?><rss><channel><item><title>Ünïcode &amp; more</title>"#
      + #"<link>https://e.org/a.torrent?x=1&y=2</link></item></channel></rss>"#
    for bigEndian in [false, true] {
      var bytes: [UInt8] = bigEndian ? [0xFE, 0xFF] : [0xFF, 0xFE]
      for unit in text.utf16 { bytes += bigEndian ? [UInt8(unit >> 8), UInt8(unit & 0xFF)] : [UInt8(unit & 0xFF), UInt8(unit >> 8)] }
      let entry = try #require(try FeedDocument.parse(Data(bytes)).entries.first)
      #expect(entry.title == "Ünïcode & more")
      #expect(entry.torrentURL == "https://e.org/a.torrent?x=1&y=2")
    }
  }

  @Test func magnetLinksAreRecognizedInEveryForm() {
    #expect(FeedText.infoHash(inMagnet: "magnet:?xt=urn:btih:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA") == String(repeating: "0", count: 40))
    #expect(FeedText.infoHash(inMagnet: "magnet:?xt=urn:btih:77777777777777777777777777777777&dn=x") == String(repeating: "f", count: 40))
    #expect(FeedText.infoHash(inMagnet: "magnet:?xt=urn:btih:nothex") == nil)
    #expect(FeedText.infoHash(inMagnet: "https://example.org/?xt=urn:btih:" + String(repeating: "a", count: 40)) == nil)
  }

  // MARK: Damaged feeds

  @Test func emptyAndWrongDocumentsAreRefused() {
    #expect(throws: FeedProblem.notAFeed) { try FeedDocument.parse(Data()) }
    #expect(throws: FeedProblem.notAFeed) { try Self.parse("<!DOCTYPE html><html><head><title>Hi</title></head><body><p>Hello<br></p></body></html>") }
    #expect(throws: FeedProblem.notAFeed) { try FeedDocument.parse(Data([0xFF, 0xFE, 0x00, 0x01, 0x02])) }
    #expect(throws: FeedProblem.notAFeed) { try Self.parse("{\"items\": []}") }
    #expect(throws: FeedProblem.unreadable) { try Self.parse("<rss><chan") }
  }

  /// A few lines of entities can grow into gigabytes, so a feed that declares any isn't read.
  @Test func entitiesAreNeverExpanded() {
    let bomb = """
      <?xml version="1.0"?><!DOCTYPE r [<!ENTITY a "aaaaaaaaaa"><!ENTITY b "&a;&a;&a;&a;&a;&a;&a;&a;&a;&a;"><!ENTITY c "&b;&b;&b;&b;&b;&b;&b;&b;&b;&b;">]>
      <rss><channel><item><title>&c;</title><link>https://example.org/x.torrent</link></item></channel></rss>
      """
    #expect(throws: FeedProblem.declaresEntities) { try Self.parse(bomb) }
    // Behind a quote that seems to begin a comment, or in another encoding, they're found all the same.
    let hidden = #"<!DOCTYPE r SYSTEM "<!--" [<!ENTITY a "aaaa"><!-- -->]><rss><channel><item><title>&a;</title><link>https://e.org/x.torrent</link></item></channel></rss>"#
    #expect(throws: FeedProblem.declaresEntities) { try Self.parse(hidden) }
    var wide: [UInt8] = [0xFF, 0xFE]
    for unit in bomb.utf16 { wide += [UInt8(unit & 0xFF), UInt8(unit >> 8)] }
    #expect(throws: FeedProblem.declaresEntities) { try FeedDocument.parse(Data(wide)) }
    #expect(throws: FeedProblem.unreadable) { try Self.parse(#"<?xml version="1.0" encoding="UTF-7"?>+ADw-rss+AD4-"#) }
    #expect(throws: FeedProblem.unreadable) { try Self.parse("<rss><channel><title>A\u{0}</title></channel></rss>") }
    // One that isn't declared here is only text.
    let external = #"<!DOCTYPE rss SYSTEM "feed.dtd"><rss><channel><item><title>&custom;</title><link>https://example.org/x.torrent</link></item></channel></rss>"#
    #expect((try? Self.parse(external))?.entries.first?.title == "&custom;")
  }

  @Test func aFeedThatBreaksOffKeepsWhatCameBefore() throws {
    let document = try Self.parse("<rss><channel><item><title>A</title><link>https://example.org/a.torrent</link></item><item><title>B")
    #expect(document.entries.map(\.title) == ["A"])
  }

  @Test func feedsHaveLimits() throws {
    let items = (0..<1_500).map { "<item><title>T\($0)</title><link>https://example.org/\($0).torrent</link></item>" }.joined()
    #expect(try Self.parse("<rss><channel>\(items)</channel></rss>").entries.count == FeedDocument.maximumEntries)
    let long = try Self.parse("<rss><channel><item><title>\(String(repeating: "a", count: 70_000))</title><link>https://e.org/a.torrent</link></item></channel></rss>")
    #expect(long.entries.first?.title.count == 1_024)
    // An item inside an item doesn't end it.
    let nested = try Self.parse(
      "<rss><channel><item><title>Outer</title><item><title>Inner</title></item><link>https://example.org/o.torrent</link></item></channel></rss>")
    #expect(nested.entries.map(\.title) == ["Outer"])
    #expect(nested.entries.first?.torrentURL == "https://example.org/o.torrent")
    // Numbers that make no sense are left out.
    let numbers = try Self.parse(
      """
      <rss xmlns:torrent="http://xmlns.ezrss.it/0.1/"><channel><item><title>N</title><link>https://e.org/n.torrent</link>
      <size>99999999999999999999 PB</size><torrent:seeds>-4</torrent:seeds></item></channel></rss>
      """)
    #expect(numbers.entries.count == 1)
    #expect(numbers.entries.first?.size == nil)
    #expect(numbers.entries.first?.seeds == nil)
  }

  // MARK: Lists of feeds

  static let opml = """
    <?xml version="1.0"?><opml version="2.0"><head><title>Mine</title></head><body>
    <outline text="TV" title="TV">
      <outline type="rss" text="Shows" xmlUrl="https://example.org/tv.xml" htmlUrl="https://example.org/"/>
      <outline text="Anime"><outline type="rss" text="Nyaa" xmlUrl="feed://nyaa.si/?page=rss&amp;c=1_2"/></outline>
    </outline>
    <outline type="rss" text="Linux" xmlUrl="https://example.org/linux.xml"/>
    <outline type="rss" text="Again" xmlUrl="https://example.org/linux.xml"/>
    <outline type="rss" text="Script" xmlUrl="javascript:alert(1)"/>
    <outline type="rss" text="File" xmlUrl="file:///etc/passwd"/>
    </body></opml>
    """

  @Test func readsListsOfFeeds() throws {
    let feeds = try OPML.parse(Data(Self.opml.utf8))
    #expect(feeds.map(\.url) == ["https://example.org/tv.xml", "http://nyaa.si/?page=rss&c=1_2", "https://example.org/linux.xml"])
    #expect(feeds.map(\.title) == ["Shows", "Nyaa", "Linux"])
    #expect(feeds.map(\.folder) == ["TV", "Anime", nil])
    #expect(feeds.first?.homepage == "https://example.org/")
  }

  @Test func listsOfFeedsReadTheSameOnceWritten() throws {
    let feeds = try OPML.parse(Data(Self.opml.utf8))
    #expect(try OPML.parse(OPML.write(feeds, title: "Mine & Yours")) == feeds)
    let tricky = [OPML.Feed(title: "<Quotes> \"&\" 'more'", url: "https://example.org/?a=1&b='2'", folder: "A"), OPML.Feed(title: "B", url: "https://example.org/b")]
    #expect(try OPML.parse(OPML.write(tricky, title: "X")) == tricky)
  }

  @Test func damagedListsOfFeedsAreRefused() throws {
    #expect(throws: OPML.Problem.unreadable) { try OPML.parse(Data()) }
    #expect(throws: OPML.Problem.unreadable) { try OPML.parse(Data("<rss><channel/></rss>".utf8)) }
    #expect(throws: OPML.Problem.unreadable) { try OPML.parse(Data(#"<!DOCTYPE opml [<!ENTITY a "b">]><opml><body/></opml>"#.utf8)) }
    #expect(throws: OPML.Problem.noFeeds) { try OPML.parse(Data(#"<opml><body><outline text="Empty"/></body></opml>"#.utf8)) }
    // Outlines in outlines without end: what came before is kept.
    let deep = String(repeating: #"<outline text="x">"#, count: 40) + #"<outline xmlUrl="https://example.org/deep.xml"/>"#
    let feeds = try OPML.parse(Data(#"<opml><body><outline xmlUrl="https://example.org/a.xml"/>\#(deep)</body></opml>"#.utf8))
    #expect(feeds.map(\.url) == ["https://example.org/a.xml"])
  }

  @Test func addressesAsFeedReadersWriteThem() {
    #expect(OPML.address("feed://example.org/rss") == "http://example.org/rss")
    #expect(OPML.address("feed:https://example.org/rss") == "https://example.org/rss")
    #expect(OPML.address("  https://example.org/rss \n") == "https://example.org/rss")
    #expect(OPML.address("ftp://example.org/rss") == nil)
    #expect(OPML.address("https://") == nil)
    #expect(OPML.address("https://example.org/a\tb") == nil)
  }

  // MARK: Dates and sizes

  @Test(arguments: [
    ("Sat, 15 Mar 2025 12:00:00 +0000", 1_742_040_000.0),
    ("15 Mar 2025 12:00 GMT", 1_742_040_000),
    ("Sat, 15 Mar 25 12:00:00 EST", 1_742_058_000),
    ("Mar 15 2025 12:00:00 +0100", 1_742_036_400),
    ("Sa, 15 Mär 2025 12:00:00 +0100", 1_742_036_400),
    ("15 juil. 2025 08:00:00 +0200", 1_752_559_200),
    ("Sat, 15 Mar 2025 12:00:00 Z", 1_742_040_000),
    ("2025-03-15T12:00:00Z", 1_742_040_000),
    ("2025-03-15T12:00:00.123+01:00", 1_742_036_400.123),
    ("2025-03-15", 1_741_996_800),
  ])
  func readsDates(_ text: String, _ seconds: Double) throws {
    let date = try #require(FeedDate.parse(text))
    #expect(abs(date.timeIntervalSince1970 - seconds) < 0.001)
  }

  @Test(arguments: ["2025-02-30", "Sat, 15 Mar 2025 25:00:00 +0000", "yesterday", "", "15 Foo 2025", "Sat, 15 Mar 2025 12:00:00 +9999"])
  func refusesDatesThatAreNone(_ text: String) {
    #expect(FeedDate.parse(text) == nil)
  }

  @Test(arguments: [
    ("734003200", 734_003_200 as Int64?),
    ("1.4 GiB", 1_503_238_554),
    ("700 MB", 734_003_200),
    ("1,4 Go", 1_503_238_554),
    ("523.5 KiB", 536_064),
    ("2,1 ГБ", 2_254_857_830),
    ("1,234 MB", 1_293_942_784),
    ("1.234,5 MB", 1_294_467_072),
    ("-5 MB", nil),
    ("lots", nil),
    ("", nil),
    ("9999999 PB", nil),
  ])
  func readsSizes(_ text: String, _ bytes: Int64?) {
    #expect(FeedSize.parse(text) == bytes)
  }

  // MARK: Being polite

  @Test func howOftenFeedsAreLookedAt() {
    #expect(FeedSchedule.interval(own: nil, asked: nil) == 1_800)
    #expect(FeedSchedule.interval(own: 60, asked: nil) == 300)
    #expect(FeedSchedule.interval(own: 600, asked: 3_600) == 3_600)
    // A feed's own wish counts up to six hours.
    #expect(FeedSchedule.interval(own: nil, asked: 604_800) == 21_600)
    #expect(FeedSchedule.interval(own: 200_000, asked: nil) == 86_400)
    #expect(FeedSchedule.pause(after: 0, interval: 1_800) == 1_800)
    #expect(FeedSchedule.pause(after: 2, interval: 1_800) == 3_600)
    #expect(FeedSchedule.pause(after: 3, interval: 1_800) == 7_200)
    #expect(FeedSchedule.pause(after: 50, interval: 1_800) == 86_400)
  }

  @Test func theNextLookKeepsToWhatServersAndFeedsSay() {
    let saturday = Date(timeIntervalSince1970: 1_742_040_000)
    #expect(FeedSchedule.next(after: saturday, interval: 1_800, failures: 0) == saturday.addingTimeInterval(1_800))
    #expect(FeedSchedule.next(after: saturday, interval: 1_800, failures: 0, retryAfter: saturday.addingTimeInterval(7_200)) == saturday.addingTimeInterval(7_200))
    #expect(FeedSchedule.next(after: saturday, interval: 1_800, failures: 0, retryAfter: saturday.addingTimeInterval(10 * 86_400)) == saturday.addingTimeInterval(86_400))
    // Not in the hours or on the days the feed says nothing changes, in UTC.
    #expect(FeedSchedule.next(after: saturday, interval: 1_800, failures: 0, skipHours: [12, 13]) == Date(timeIntervalSince1970: 1_742_047_200))
    #expect(FeedSchedule.next(after: saturday, interval: 1_800, failures: 0, skipDays: [7]) == Date(timeIntervalSince1970: 1_742_083_200))
  }

  @Test func whatServersAnswer() {
    let now = Date(timeIntervalSince1970: 1_742_040_000)
    let fresh = FeedAnswer(status: 200, headers: ["ETag": "\"abc\"", "Last-Modified": "Sat, 15 Mar 2025 12:00:00 GMT", "Cache-Control": "public, max-age=600"], now: now)
    #expect(fresh.kind == .content)
    #expect(fresh.validators.requestHeaders == ["If-None-Match": "\"abc\"", "If-Modified-Since": "Sat, 15 Mar 2025 12:00:00 GMT"])
    #expect(fresh.maxAge == 600)
    #expect(FeedAnswer(status: 304, headers: [:], now: now).kind == .notModified)
    #expect(FeedAnswer(status: 401, headers: [:], now: now).kind == .failed(.needsLogin(401)))
    #expect(FeedAnswer(status: 410, headers: [:], now: now).kind == .failed(.notFound(410)))
    #expect(FeedAnswer(status: 418, headers: [:], now: now).kind == .failed(.server(418)))
    let busy = FeedAnswer(status: 503, headers: ["retry-after": "120"], now: now)
    #expect(busy.kind == .failed(.busy))
    #expect(busy.retryAfter == now.addingTimeInterval(120))
    // A server can't make Swirl wait longer than a day.
    #expect(FeedAnswer(status: 429, headers: ["Retry-After": "Sat, 22 Mar 2025 12:00:00 GMT"], now: now).retryAfter == now.addingTimeInterval(86_400))
    // What a server sends back is only repeated if it can't change the request.
    #expect(FeedValidators(etag: "abc\r\nX-Evil: 1", lastModified: String(repeating: "a", count: 600)).isEmpty)
  }

  // MARK: Logins

  @Test func loginsOnlyGoWhereTheyBelong() {
    let feed = URL(string: "https://tracker.example/rss")!
    #expect(FeedLogin.belongs(URL(string: "https://tracker.example/dl/1.torrent")!, toFeedAt: feed))
    #expect(FeedLogin.belongs(URL(string: "https://dl.tracker.example/1.torrent")!, toFeedAt: feed))
    #expect(!FeedLogin.belongs(URL(string: "https://elsewhere.example/1.torrent")!, toFeedAt: feed))
    #expect(!FeedLogin.belongs(URL(string: "https://eviltracker.example/1.torrent")!, toFeedAt: feed))
    #expect(!FeedLogin.belongs(URL(string: "http://tracker.example/1.torrent")!, toFeedAt: feed))
    #expect(FeedLogin.maySend(to: URL(string: "http://192.168.1.10:9117/rss")!))
    #expect(!FeedLogin.maySend(to: URL(string: "http://tracker.example/rss")!))
  }

  @Test func loginsAreChecked() throws {
    #expect(throws: FeedLoginProblem.colonInName) { try FeedLogin.checked(username: "a:b", password: "", cookie: "") }
    #expect(throws: FeedLoginProblem.unusableCookie) { try FeedLogin.checked(username: "", password: "", cookie: "uid=1\r\nX-Evil: 1") }
    #expect(throws: FeedLoginProblem.unusableText) { try FeedLogin.checked(username: "me", password: "pa\nss", cookie: "") }
    #expect(try FeedLogin.checked(username: " me ", password: "secret", cookie: "").headers == ["Authorization": "Basic bWU6c2VjcmV0"])
    #expect(try FeedLogin.checked(username: "", password: "", cookie: "uid=1; pass=2").headers == ["Cookie": "uid=1; pass=2"])
  }

  /// A server that sends Swirl on to another one doesn't get the login along.
  @Test func aLoginDoesNotFollowARedirectToAnotherServer() {
    var original = URLRequest(url: URL(string: "https://tracker.example/rss")!)
    original.setValue("Basic abc", forHTTPHeaderField: "Authorization")
    original.setValue("uid=1", forHTTPHeaderField: "Cookie")
    func redirect(_ address: String) -> URLRequest {
      var request = URLRequest(url: URL(string: address)!)
      request.setValue("Basic abc", forHTTPHeaderField: "Authorization")
      request.setValue("uid=1", forHTTPHeaderField: "Cookie")
      return LimitedLoader.withoutLogin(request, unlessLike: original)
    }
    #expect(redirect("https://tracker.example/rss2").value(forHTTPHeaderField: "Authorization") == "Basic abc")
    #expect(redirect("https://cdn.example/rss").value(forHTTPHeaderField: "Authorization") == nil)
    #expect(redirect("https://cdn.example/rss").value(forHTTPHeaderField: "Cookie") == nil)
    #expect(redirect("http://tracker.example/rss").value(forHTTPHeaderField: "Authorization") == nil)
  }
}
