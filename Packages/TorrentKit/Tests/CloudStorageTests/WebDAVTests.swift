import CryptoKit
import Foundation
import Testing
@testable import CloudStorage

/// What's WebDAV's own: reading its answers strictly, finding out what a server is, signing in, and never replacing anything,
/// also on a server that ignores the conditions it's sent. The servers are simulated. `DriveTests` and `ArrivalTests` run
/// WebDAV through what every service passes.
@Suite("WebDAV", .serialized, .timeLimit(.minutes(2)))
struct WebDAVTests {
  private static let nextcloud = SimulatedWebDAV(host: "nextcloud.webdav.test", style: .nextcloud)
  /// Like nginx, which replaces what's there although it's asked not to.
  private static let nas = SimulatedWebDAV(host: "nas.webdav.test", style: .plain, ignoresConditions: true)
  private static let digest = SimulatedWebDAV(host: "digest.webdav.test", style: .plain, usesDigest: true)
  private static let ready: Void = { for server in [nextcloud, nas, digest] { SimulatedServices.add(server, at: server.host) } }()

  private static func drive(_ address: String, password: String = SimulatedWebDAV.password) -> WebDAVDrive {
    _ = ready
    return WebDAVDrive(
      CloudAccount(provider: .webdav, name: "", values: [.host: address, .username: SimulatedWebDAV.user, .password: password]), partSize: 5 * 1_048_576)
  }

  private static func random(_ count: Int) -> Data { Data((0..<count).map { _ in UInt8.random(in: 0...255) }) }

  private static func multistatus(_ body: String) -> Data {
    Data("<?xml version=\"1.0\" encoding=\"utf-8\"?><d:multistatus xmlns:d=\"DAV:\">\(body)</d:multistatus>".utf8)
  }

  // MARK: Answers

  @Test func readsAnswersAsServersWriteThem() throws {
    let data = Data(
      """
      <?xml version="1.0" encoding="UTF-8"?>
      <!-- A comment. -->
      <multistatus xmlns="DAV:" xmlns:oc="http://owncloud.org/ns"><response><href>/dav/Films%20%26%20S%C3%A9ries/</href>
      <propstat><prop><resourcetype><collection/></resourcetype><getlastmodified>Sun, 06 Nov 1994 08:49:37 GMT</getlastmodified></prop>
      <status>HTTP/1.1 200 OK</status></propstat><propstat><prop><getcontentlength/><oc:size/></prop><status>HTTP/1.1 404 Not Found</status>
      </propstat></response><response><href>/dav/a&amp;b&#x1F3AC;.bin</href><propstat><prop><getcontentlength> 12 </getcontentlength>
      <resourcetype/><oc:fileid><![CDATA[42]]></oc:fileid></prop><status>HTTP/1.1 200 OK</status></propstat></response></multistatus>
      """.utf8)
    let responses = try #require(DAVXML.multistatus(data))
    #expect(responses.count == 2)
    #expect(responses[0].properties[.dav("resourcetype")]?.children == [.dav("collection")])
    // Only what the server has, not what its second propstat says it doesn't.
    #expect(responses[0].properties[.dav("getcontentlength")] == nil)
    #expect(responses[1].href == "/dav/a&b🎬.bin" && responses[1].properties[.dav("getcontentlength")]?.text == "12")
    #expect(responses[1].properties[.owncloud("fileid")]?.text == "42")
    let items = WebDAVDrive.items(responses, in: "", at: try #require(URL(string: "https://nas.test/dav/")))
    #expect(items.map(\.path) == ["Films & Séries", "a&b🎬.bin"] && items[0].isFolder && items[1].size == 12)
    #expect(items[0].modified == Date(timeIntervalSince1970: 784_111_777))
  }

  /// Answers that are damaged, too large, or try what XML can do beyond saying things, aren't read.
  @Test(arguments: [
    "",
    "<d:multistatus xmlns:d=\"DAV:\"><d:response><d:href>/a</d:href>",
    "<?xml version=\"1.0\"?><!DOCTYPE d [<!ENTITY a \"aaaaaaaaaa\"><!ENTITY b \"&a;&a;&a;&a;&a;\">]><d:multistatus xmlns:d=\"DAV:\">&b;</d:multistatus>",
    "<!DOCTYPE d SYSTEM \"https://example.com/d.dtd\"><d:multistatus xmlns:d=\"DAV:\"/>",
    "<d:multistatus xmlns:d=\"DAV:\"><d:response><d:href>&nbsp;</d:href></d:response></d:multistatus>",
    "<d:multistatus xmlns:d=\"DAV:\"><d:response><d:href>&#0;</d:href></d:response></d:multistatus>",
    "<x:multistatus xmlns:d=\"DAV:\"/>",
    "<d:multistatus xmlns:d=\"DAV:\"><d:response></d:multistatus>",
    "<d:multistatus xmlns:d=\"DAV:\"/><d:multistatus xmlns:d=\"DAV:\"/>",
    "<d:error xmlns:d=\"DAV:\"/>",
    "<?xml version=\"1.0\" encoding=\"ISO-8859-1\"?><d:multistatus xmlns:d=\"DAV:\"/>",
    "<d:multistatus xmlns:d=\"DAV:\"><d:response><d:href>/a\u{1}</d:href></d:response></d:multistatus>",
    "<d:multistatus xmlns:d=\"DAV:\" a=\"1\"b=\"2\"/>",
    "<d:multistatus xmlns:d=\"DAV:\" a=\"<\"/>",
    "text<d:multistatus xmlns:d=\"DAV:\"/>",
    "<d:multistatus xmlns:d=\"DAV:\"><:a/></d:multistatus>",
    "<d:multistatus xmlns:d=\"DAV:\">" + String(repeating: "<d:a>", count: 40) + String(repeating: "</d:a>", count: 40) + "</d:multistatus>",
  ])
  func refusesDamagedAnswers(_ text: String) {
    #expect(DAVXML.multistatus(Data(text.utf8)) == nil)
  }

  @Test func keepsWithinItsLimits() {
    let three = Self.multistatus(String(repeating: "<d:response><d:href>/a</d:href></d:response>", count: 3))
    #expect(DAVXML.multistatus(three)?.count == 3)
    #expect(DAVXML.multistatus(three, limits: .init(responses: 2)) == nil)
    let long = Self.multistatus("<d:response><d:href>/\(String(repeating: "a", count: 200))</d:href></d:response>")
    #expect(DAVXML.multistatus(long, limits: .init(text: 100)) == nil)
    // Text that isn't UTF-8 makes its response unusable, not the whole answer.
    var bad = Data("<d:multistatus xmlns:d=\"DAV:\"><d:response><d:href>/".utf8)
    bad += Data([0xFF, 0xFE]) + Data("</d:href></d:response><d:response><d:href>/b</d:href></d:response></d:multistatus>".utf8)
    #expect(DAVXML.multistatus(bad)?.map(\.href) == ["/b"])
  }

  /// Responses about anything but what's right inside the folder are left out, and so are names that don't work everywhere,
  /// sizes that can't be, and the same name twice.
  @Test func takesOnlyWhatIsInsideTheFolder() throws {
    func entry(_ href: String, size: String = "1") -> String {
      "<d:response><d:href>\(href)</d:href><d:propstat><d:prop><d:getcontentlength>\(size)</d:getcontentlength><d:resourcetype/></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>"
    }
    let body = [
      entry("/dav/films/"), entry("/dav/films/one.mp4"), entry("https://nas.test/dav/films/two.mp4", size: "-5"), entry("/dav/elsewhere.mp4"),
      entry("/dav/films/deeper/three.mp4"), entry("/dav/films/..%2Fescape"), entry("/dav/films/.."), entry("/dav/films/one.mp4"),
      entry("relative.mp4"), entry("/dav/films/huge.bin", size: "99999999999999999999"), entry("/dav/films/bad%ZZ"),
      "<d:response><d:href>/dav/films/status-only.bin</d:href><d:status>HTTP/1.1 403 Forbidden</d:status></d:response>",
    ].joined()
    let responses = try #require(DAVXML.multistatus(Self.multistatus(body)))
    let items = WebDAVDrive.items(responses, in: "films", at: try #require(URL(string: "https://nas.test/dav/films/")))
    #expect(items.map(\.path) == ["films/one.mp4", "films/two.mp4", "films/huge.bin"])
    #expect(items.map(\.size) == [1, nil, nil])
  }

  // MARK: Addresses and signing in

  @Test func takesPlainHTTPOnlyAtHome() throws {
    #expect(try WebDAVAddress("cloud.example.com").url.absoluteString == "https://cloud.example.com/")
    #expect(try WebDAVAddress(" https://me:pw@cloud.example.com/remote.php/dav?x=1#y ").url.absoluteString == "https://cloud.example.com/remote.php/dav/")
    for local in ["http://192.168.1.5:5005/dav", "http://10.0.0.2", "http://172.20.1.1", "http://nas.local:5005", "http://diskstation", "http://[fd00::1]:8080/"] {
      #expect(try WebDAVAddress(local).isEncrypted == false, "\(local)")
    }
    for outside in ["http://example.com", "http://8.8.8.8", "http://172.32.0.1", "http://[2001:db8::1]/"] {
      #expect(throws: CloudError.self, "\(outside)") { _ = try WebDAVAddress(outside) }
    }
    #expect(throws: CloudError.insecureAddress("example.com")) { _ = try WebDAVAddress("http://example.com/dav") }
    #expect(throws: CloudError.hostNotFound("ftp://files.example.com")) { _ = try WebDAVAddress("ftp://files.example.com") }
  }

  /// The examples of RFC 7616, 3.9.1.
  @Test func signsInWithDigest() {
    let challenge = WebDAVSignIn.digestChallenge([
      "realm": "http-auth@example.org", "qop": "auth, auth-int", "algorithm": "MD5", "nonce": "7ypf/xlj9XXwfDPEoM4URrv/xwf94BcCAzFZH4GiTo0v",
      "opaque": "FQhe/qaU925kfnzjCev0ciny7QMkPqMAFRtzCUYo5tdS",
    ])
    #expect(challenge?.qop == "auth")
    let cnonce = "f2/wE4q74E6zIJEtWaHKaf5wv/H5QzzpXusqGemxURZJ"
    if var md5 = challenge {
      md5.count = 1
      let header = WebDAVSignIn.digest(md5, user: "Mufasa", password: "Circle of Life", method: "GET", uri: "/dir/index.html", cnonce: cnonce)
      #expect(header.contains("response=\"8ca523f5e9506fed4657c9700eebdbec\"") && header.contains("nc=00000001"))
      var sha = md5
      sha.algorithm = "SHA-256"
      let other = WebDAVSignIn.digest(sha, user: "Mufasa", password: "Circle of Life", method: "GET", uri: "/dir/index.html", cnonce: cnonce)
      #expect(other.contains("response=\"753927fa0e85d155564e2e272a28d1802ca10daf4496794697cf8db5856cb6c1\""))
    }
    let parsed = WebDAVSignIn.challenges("Basic realm=\"a, b\", Digest realm=\"x\", nonce=\"y\\\"z\", qop=auth, Bearer abc==")
    #expect(parsed.map { $0.scheme } == ["basic", "digest", "bearer"])
    #expect(parsed[0].parameters["realm"] == "a, b" && parsed[1].parameters["nonce"] == "y\"z" && parsed[1].parameters["qop"] == "auth")
    // Hashing every body isn't offered, and neither is what isn't one of RFC 7616's algorithms.
    #expect(WebDAVSignIn.digestChallenge(["realm": "r", "nonce": "n", "qop": "auth-int"]) == nil)
    #expect(WebDAVSignIn.digestChallenge(["realm": "r", "nonce": "n", "algorithm": "SHA-512"]) == nil)
  }

  @Test func worksWithDigestServers() async throws {
    #expect(try await Self.drive("https://digest.webdav.test/dav").validate())
    await #expect(throws: CloudError.invalidCredentials) { _ = try await Self.drive("https://digest.webdav.test/dav", password: "wrong").list("") }
  }

  @Test func fingerprintsCertificates() {
    let fingerprint = ServerTrust.fingerprint(of: Data("certificate".utf8))
    #expect(fingerprint.count == 95 && fingerprint.split(separator: ":").count == 32 && fingerprint == fingerprint.uppercased())
    #expect(ServerTrust(pinned: fingerprint.lowercased().replacingOccurrences(of: ":", with: " ")).pinned == ServerTrust.normalized(fingerprint))
    #expect(ServerTrust(pinned: "").pinned == nil)
  }

  // MARK: Servers

  /// The server's address is enough: Nextcloud says what it is, who signed in, and that it takes files in parts.
  @Test func findsNextcloudFromItsAddress() async throws {
    let drive = Self.drive("nextcloud.webdav.test")
    let layout = try await drive.layout()
    #expect(layout.root.absoluteString == "https://nextcloud.webdav.test/remote.php/dav/files/alice/")
    #expect(layout.cloud?.uploads?.absoluteString == "https://nextcloud.webdav.test/remote.php/dav/uploads/alice/")
    #expect(layout.cloud?.isNextcloud == true && drive.capabilities.contains([.share, .trash, .search, .space]))
    let inside = try await Self.drive("https://nextcloud.webdav.test/remote.php/dav/files/alice/").layout()
    #expect(inside.root == layout.root && inside.cloud?.user == "alice")
    await #expect(throws: CloudError.invalidCredentials) { _ = try await Self.drive("nextcloud.webdav.test", password: "wrong").list("") }
    await #expect(throws: CloudError.notWebDAV) { _ = try await Self.drive("https://nas.webdav.test/nowhere").list("") }
  }

  /// A server that ignores `If-None-Match`: the file waits as "….part", which is looked at before it starts, and gets its
  /// name with `Overwrite: F`, so something that appeared meanwhile stays.
  @Test func neverReplacesOnServersThatIgnoreConditions() async throws {
    let drive = Self.drive("https://nas.webdav.test/dav"), data = Self.random(9_000_000)
    let writer = try await drive.write(to: "race/film.bin", size: Int64(data.count), resuming: nil) { _ in }
    try await writer.write(data)
    Self.nas.put("race/film.bin", Data("Theirs".utf8))
    try await writer.finish()
    let receipt = try #require(await writer.receipt)
    #expect(receipt.path == "race/film 2.bin" && receipt.verification == .sizeMatches && receipt.sha256 == digestSHA256(data))
    #expect(Self.nas.file("race/film.bin") == Data("Theirs".utf8) && Self.nas.file("race/film 2.bin") == data)
    #expect(try await drive.readBack(receipt.path, size: receipt.size, sha256: digestSHA256(data)))
    #expect(await writer.checkpoint() == nil)

    // Another upload under the same name is on its way: it isn't touched.
    Self.nas.put("race/clip.bin.part", Data("On its way".utf8))
    await #expect(throws: CloudError.alreadyExists("clip.bin")) { _ = try await drive.write(to: "race/clip.bin", size: 1, resuming: nil) { _ in } }

    // A cancelled one leaves nothing behind.
    let cancelled = try await drive.write(to: "race/gone.bin", size: 12_000_000, resuming: nil) { _ in }
    try await cancelled.write(Self.random(6_000_000))
    await cancelled.cancel()
    #expect(Self.nas.file("race/gone.bin.part") == nil && Self.nas.file("race/gone.bin") == nil)

    // A server that keeps less than was sent is noticed by the size.
    Self.nas.faults.set(.cutsFile, times: 1)
    let cut = try await drive.write(to: "race/cut.bin", size: 300_000, resuming: nil) { _ in }
    await #expect(throws: CloudError.damaged("cut.bin")) {
      try await cut.write(Self.random(300_000))
      try await cut.finish()
    }
    Self.nas.faults.reset()
    #expect(Self.nas.file("race/cut.bin.part") == nil && Self.nas.file("race/cut.bin") == nil)
    for item in try await drive.list("") { try await drive.delete(item) }
  }

  /// Renaming, moving and copying happen at the server, and never take a name that's taken.
  @Test(arguments: ["nextcloud.webdav.test", "https://nas.webdav.test/dav"]) func organizesAtTheServer(_ address: String) async throws {
    let drive = Self.drive(address), server = address.contains("nas") ? Self.nas : Self.nextcloud
    server.put("box/a.txt", Data("A".utf8))
    server.put("box/b.txt", Data("B".utf8))
    server.put("box/inner/c.txt", Data("C".utf8))
    let items = try await drive.list("box")
    let a = try #require(items.first { $0.name == "a.txt" }), inner = try #require(items.first { $0.name == "inner" })
    await #expect(throws: CloudError.alreadyExists("b.txt")) { _ = try await drive.rename(a, to: "b.txt") }
    let renamed = try await drive.rename(a, to: "d.txt")
    #expect(renamed.path == "box/d.txt" && server.file("box/d.txt") == Data("A".utf8) && server.file("box/a.txt") == nil)
    let copied = try await drive.copy(inner, to: "")
    #expect(copied.path == "inner" && copied.isFolder && server.file("inner/c.txt") == Data("C".utf8) && server.file("box/inner/c.txt") != nil)
    await #expect(throws: CloudError.alreadyExists("inner")) { _ = try await drive.move(inner, to: "") }
    await #expect(throws: CloudError.intoItself) { _ = try await drive.move(inner, to: "box/inner") }
    let moved = try await drive.move(renamed, to: "inner")
    #expect(moved.path == "inner/d.txt" && server.file("inner/d.txt") == Data("A".utf8))
    let space = try await drive.space()
    #expect(space.used != nil && space.available != nil && space.total == (space.used ?? 0) + (space.available ?? 0))
    let found = try await drive.search("C.TXT", in: "")
    #expect(Set(found.map(\.path)) == ["box/inner/c.txt", "inner/c.txt"])
    for item in try await drive.list("") { try await drive.delete(item) }
  }

  /// Uploads in parts that were never put together are listed, and can be removed.
  /// Nextcloud's links end on the day after the chosen time is up, which it's asked for with `expireDate`. A link that's there
  /// is only used again if it ends on the same day, and a server that makes every link end offers nothing longer.
  @Test func sharesLinksForAsLongAsChosen() async throws {
    let late = Date(timeIntervalSince1970: 1_769_988_600)  // 2026-02-01, 23:30 UTC
    #expect(WebDAVDrive.expiry(of: .day, from: late) == "2026-02-03")
    #expect(WebDAVDrive.expiry(of: .week, from: late) == "2026-02-09")
    #expect(WebDAVDrive.expiry(of: .month, from: late) == "2026-03-04")
    #expect(WebDAVDrive.expiry(of: .unlimited, from: late) == nil)

    let drive = Self.drive("nextcloud.webdav.test")
    try await drive.createFolder("Links")
    let writer = try await drive.write(to: "Links/film.mkv", size: 4, resuming: nil) { _ in }
    try await writer.write(Data("film".utf8))
    try await writer.finish()
    let item = CloudItem(path: "Links/film.mkv", isFolder: false, size: 4)
    #expect(drive.linkLifetimes == [.unlimited, .day, .week, .month])
    let week = try await drive.shareLink(for: item, lasting: .week)
    let weekShare = try #require(Self.nextcloud.shares.last)
    // Made a moment ago, which may have been just before midnight.
    let days = [WebDAVDrive.expiry(of: .week), WebDAVDrive.expiry(of: .week, from: .now - 60)]
    #expect(weekShare.url == week.absoluteString && weekShare.path == "/Links/film.mkv" && days.contains(weekShare.expiration))
    #expect(try await drive.shareLink(for: item, lasting: .week) == week)
    let lasting = try await drive.shareLink(for: item, lasting: .unlimited)
    #expect(lasting != week && Self.nextcloud.shares.last?.expiration == nil)
    #expect(try await drive.shareLink(for: item) == week)
    #expect(Self.nextcloud.shares.filter { $0.path == "/Links/film.mkv" }.count == 2)

    let enforcing = SimulatedWebDAV(host: "enforcing.webdav.test", style: .nextcloud, mostLinkDays: 7)
    SimulatedServices.add(enforcing, at: enforcing.host)
    let strict = Self.drive("enforcing.webdav.test")
    _ = try await strict.list("")
    #expect(strict.linkLifetimes == [.day, .week])
    #expect(Self.drive("https://nas.webdav.test/dav").linkLifetimes.isEmpty)
    try await drive.delete(CloudItem(path: "Links", isFolder: true))
  }

  @Test func tidiesUnfinishedUploads() async throws {
    let drive = Self.drive("nextcloud.webdav.test")
    let writer = try await drive.write(to: "left/file.bin", size: 30_000_000, resuming: nil) { _ in }
    try await writer.write(Self.random(16_000_000))
    try await Task.sleep(for: .seconds(1))
    #expect(Self.nextcloud.unfinishedUploads == 1)
    let found = try await drive.listUnfinished().uploads
    let upload = try #require(found.first)
    #expect(found.count == 1 && upload.kind == .webdav && upload.expires != nil)
    try await drive.discard(upload)
    #expect(Self.nextcloud.unfinishedUploads == 0)
    await writer.cancel()
    for item in try await drive.list("") { try await drive.delete(item) }
  }
}
