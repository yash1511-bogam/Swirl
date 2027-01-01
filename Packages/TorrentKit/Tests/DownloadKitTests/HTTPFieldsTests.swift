import Foundation
import Testing

@testable import DownloadKit

/// Every header comes from a stranger.
@Suite("HTTP fields", .timeLimit(.minutes(1)))
struct HTTPFieldsTests {
  private func facts(_ headers: [String: String], status: Int = 200) throws -> ResponseFacts {
    let url = try #require(URL(string: "https://files.test/dir/file.iso"))
    let response = try #require(HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers))
    return ResponseFacts(response)
  }

  @Test func contentRanges() throws {
    let part = try #require(ContentRange("bytes 0-499/1234"))
    #expect(part.range == 0..<500)
    #expect(part.size == 1234)
    let unknown = try #require(ContentRange("bytes 100-199/*"))
    #expect(unknown.range == 100..<200)
    #expect(unknown.size == nil)
    let unsatisfied = try #require(ContentRange("bytes */1234"))
    #expect(unsatisfied.range == nil)
    #expect(unsatisfied.size == 1234)
    // The last byte of a file of 100 GB.
    let large = try #require(ContentRange("bytes 107374182399-107374182399/107374182400"))
    #expect(large.range == 107_374_182_399..<107_374_182_400)
    #expect(large.size == 107_374_182_400)
  }

  @Test(arguments: [
    "bytes 5-4/10", "bytes 0-10/10", "bytes */*", "bytes -1-5/10", "bytes 0-5", "items 0-5/10", "bytes 0-5/10x", "bytes 0x5-9/10", "bytes +1-5/10",
    "bytes 99999999999999999-99999999999999999/99999999999999999999", "bytes 0-5/2251799813685249", "", String(repeating: "9", count: 200),
  ])
  func brokenContentRanges(_ text: String) {
    #expect(ContentRange(text) == nil)
  }

  @Test func entityTags() {
    #expect(EntityTag("\"abc\"")?.isWeak == false)
    #expect(EntityTag("W/\"abc\"")?.isWeak == true)
    #expect(EntityTag("\"abc\"")?.value == "\"abc\"")
    for broken in ["abc", "\"a\"b\"", "\"\u{0}\"", "W/abc", "\"", "\"a b\"", String(repeating: "\"", count: 600)] { #expect(EntityTag(broken) == nil) }
  }

  @Test func onlyStrongValidatorsJoinParts() throws {
    let weak = try facts(["ETag": "W/\"x\""])
    #expect(weak.validator == nil)
    let strong = try facts(["ETag": "\"x\""])
    #expect(strong.validator == DownloadValidator(etag: "\"x\""))
    // A modification time is only strong when the answer is at least a second younger (RFC 9110 8.8.2.2).
    let dated = try facts(["Last-Modified": "Sun, 06 Nov 1994 08:49:37 GMT", "Date": "Sun, 06 Nov 1994 08:49:38 GMT"])
    #expect(dated.validator?.lastModified == Date(timeIntervalSince1970: 784_111_777))
    let sameSecond = try facts(["Last-Modified": "Sun, 06 Nov 1994 08:49:37 GMT", "Date": "Sun, 06 Nov 1994 08:49:37 GMT"])
    #expect(sameSecond.validator == nil)
    let undated = try facts(["Last-Modified": "Sun, 06 Nov 1994 08:49:37 GMT"])
    #expect(undated.validator == nil)
    #expect(DownloadValidator(etag: "\"x\"").isSame(as: DownloadValidator(etag: "\"x\"", lastModified: Date())))
    #expect(!DownloadValidator(etag: "\"x\"").isSame(as: DownloadValidator(etag: "\"y\"")))
    #expect(!DownloadValidator(etag: "\"x\"").isSame(as: nil))
    #expect(DownloadValidator(etag: "\"x\"").ifRange == "\"x\"")
    #expect(DownloadValidator(lastModified: Date(timeIntervalSince1970: 784_111_777)).ifRange == "Sun, 06 Nov 1994 08:49:37 GMT")
  }

  @Test func dates() {
    let expected = Date(timeIntervalSince1970: 784_111_777)
    #expect(HTTPDate.parse("Sun, 06 Nov 1994 08:49:37 GMT") == expected)
    #expect(HTTPDate.parse("Sunday, 06-Nov-94 08:49:37 GMT") == expected)
    #expect(HTTPDate.parse("Sun Nov  6 08:49:37 1994") == expected)
    #expect(HTTPDate.format(expected) == "Sun, 06 Nov 1994 08:49:37 GMT")
    #expect(HTTPDate.format(Date(timeIntervalSince1970: 951_868_799)) == "Tue, 29 Feb 2000 23:59:59 GMT")
    #expect(HTTPDate.parse("Tue, 19 Jan 2038 03:14:08 GMT") == Date(timeIntervalSince1970: 2_147_483_648))
    for broken in [
      "", "Sun, 32 Nov 1994 08:49:37 GMT", "Sun, 06 Foo 1994 08:49:37 GMT", "Sun, 06 Nov 1994 25:00:00 GMT", "06 Nov 1994", "Sun, 06 Nov 1994 8:49:37 GMT",
      "Sun, 06 Nov 1994 08:49:37 PST", String(repeating: "a", count: 100),
    ] {
      #expect(HTTPDate.parse(broken) == nil)
    }
  }

  @Test func suggestedNames() {
    #expect(ContentDisposition.fileName("attachment; filename=\"report.pdf\"") == "report.pdf")
    #expect(ContentDisposition.fileName("attachment; filename=plain.txt") == "plain.txt")
    #expect(ContentDisposition.fileName("attachment; filename=\"fallback.txt\"; filename*=UTF-8''na%C3%AFve%20file.txt") == "naïve file.txt")
    #expect(ContentDisposition.fileName("attachment; filename*=iso-8859-1'en'%A3%20rates.txt") == "£ rates.txt")
    #expect(ContentDisposition.fileName("attachment; filename=\"a\\\"b.txt\"") == "a\"b.txt")
    #expect(ContentDisposition.fileName("attachment; filename=\"semi;colon.txt\"") == "semi;colon.txt")
    // UTF-8 sent as it is arrives read as Latin-1, and is read again.
    #expect(ContentDisposition.fileName("attachment; filename=\"Ã¼ber.txt\"") == "über.txt")
    #expect(ContentDisposition.fileName("attachment; filename*=UTF-8''%ZZ.txt") == nil)
    #expect(ContentDisposition.fileName("attachment; filename=\"first.txt\"; filename=\"second.txt\"") == "first.txt")
    #expect(ContentDisposition.fileName("inline") == nil)
    #expect(ContentDisposition.fileName(String(repeating: "x", count: 5_000)) == nil)
  }

  @Test func digestsFromServers() throws {
    let sha256 = Data(base64Encoded: "LPJNul+wow4m6DsqxbninhsWHlwfp0JecwQzYpOLmCQ=")
    let found = DigestFields.structured("sha-256=:LPJNul+wow4m6DsqxbninhsWHlwfp0JecwQzYpOLmCQ=:, md5=:AAAA:, unixsum=:abc:, sha-512=:not base64!:")
    #expect(found.count == 1)
    #expect(found.first?.algorithm == .sha256)
    #expect(found.first?.value == sha256)
    #expect(found.first?.origin == .server)
    let legacy = DigestFields.legacy("SHA-256=LPJNul+wow4m6DsqxbninhsWHlwfp0JecwQzYpOLmCQ=, MD5=XUFAKrxLKna5cZ2REBfFkg==, SHA=garbage")
    #expect(legacy.map(\.algorithm) == [.sha256, .md5])
    #expect(DigestFields.contentMD5("XUFAKrxLKna5cZ2REBfFkg==")?.value == Data(hex: "5d41402abc4b2a76b9719d911017c592"))
    #expect(DigestFields.contentMD5("short") == nil)
    // The digest of a part is only for that part.
    let part = try facts(["Content-Digest": "sha-256=:LPJNul+wow4m6DsqxbninhsWHlwfp0JecwQzYpOLmCQ=:", "Content-Range": "bytes 0-4/10"], status: 206)
    #expect(part.digests.isEmpty)
    #expect(part.partDigests.count == 1)
    let whole = try facts(["Content-Digest": "sha-256=:LPJNul+wow4m6DsqxbninhsWHlwfp0JecwQzYpOLmCQ=:", "Content-Length": "5"], status: 200)
    #expect(whole.digests.count == 1)
    // A packed answer's digests are of what was packed.
    let packed = try facts(["Content-Digest": "sha-256=:LPJNul+wow4m6DsqxbninhsWHlwfp0JecwQzYpOLmCQ=:", "Content-Encoding": "gzip"], status: 200)
    #expect(packed.digests.isEmpty)
    #expect(packed.size == nil)
  }

  @Test func digestsPeopleWrite() throws {
    let hex = "2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824"
    #expect(DownloadDigest(text: hex)?.algorithm == .sha256)
    #expect(DownloadDigest(text: "SHA-256:\(hex.uppercased())")?.algorithm == .sha256)
    #expect(DownloadDigest(text: "sha256-LPJNul+wow4m6DsqxbninhsWHlwfp0JecwQzYpOLmCQ=")?.value == Data(hex: hex))
    #expect(DownloadDigest(text: "2cf2 4dba 5fb0 a30e 26e8 3b2a c5b9 e29e 1b16 1e5c 1fa7 425e 7304 3362 938b 9824")?.value == Data(hex: hex))
    #expect(DownloadDigest(text: "aaf4c61ddcc5e8a2dabede0f3b482cd9aea9434d")?.algorithm == .sha1)
    #expect(DownloadDigest(text: "sha512:\(hex)") == nil)
    #expect(DownloadDigest(text: "not a hash") == nil)
    #expect(DownloadDigest(text: String(repeating: "a", count: 1_000)) == nil)
    let digest = try #require(DownloadDigest(text: hex))
    #expect(digest.hex == hex)
  }

  @Test func mirrorsAndMetalinksFromLinks() throws {
    let header =
      "<https://m1.test/file.iso>; rel=duplicate; pri=1; geo=de, <//m2.test/file.iso>; rel=\"duplicate\"; pri=2, <file.meta4>; rel=describedby; type=\"application/metalink4+xml\", <https://x.test/a,b>; rel=duplicate, junk, <>; rel=duplicate"
    let links = LinkField.parse(header, base: URL(string: "https://files.test/dir/file.iso"))
    #expect(links.map(\.url.absoluteString).contains("https://x.test/a,b"))
    let answer = try facts(["Link": header])
    #expect(answer.duplicates.map(\.url.absoluteString).prefix(2) == ["https://m1.test/file.iso", "https://m2.test/file.iso"])
    #expect(answer.duplicates.first?.priority == 1)
    #expect(answer.duplicates.first?.location == "de")
    #expect(answer.metalinks.map(\.absoluteString) == ["https://files.test/dir/file.meta4"])
  }

  @Test func retryAfter() {
    #expect(RetryAfter.seconds("120") == 120)
    let now = Date(timeIntervalSince1970: 784_111_700)
    #expect(RetryAfter.seconds("Sun, 06 Nov 1994 08:49:37 GMT", now: now) == 77)
    #expect(RetryAfter.seconds("Sun, 06 Nov 1994 08:49:37 GMT", now: Date(timeIntervalSince1970: 784_111_800)) == 0)
    #expect(RetryAfter.seconds("-5") == nil)
    #expect(RetryAfter.seconds("soon") == nil)
    #expect(RetryAfter.seconds("99999999999") == nil)
  }

  @Test func parametersAndLists() {
    #expect(HTTPText.parameters("attachment; Name=\"a;b\"; x=1; X=2")["name"] == "a;b")
    #expect(HTTPText.parameters("attachment; x=1; X=2")["x"] == "1")
    #expect(HTTPText.split("a, \"b,c\", <d,e>, f", separator: ",", limit: 10).count == 4)
    #expect(HTTPText.split(Substring(String(repeating: "a,", count: 100)), separator: ",", limit: 16).count == 16)
    #expect(HTTPText.fieldValue("ok", limit: 10) == "ok")
    #expect(HTTPText.fieldValue("line\r\nbreak", limit: 100) == nil)
    #expect(HTTPText.fieldValue(String(repeating: "a", count: 11), limit: 10) == nil)
  }

  @Test func signInsOnlySendWhatMaySafelyGo() {
    let signIn = DownloadSignIn(
      user: "me", password: "secret", cookies: "a=1; b=2",
      headers: ["X-Token": "abc", "Host": "evil.test", "Range": "bytes=0-", "Bad Name": "x", "X-Break": "a\r\nInjected: yes", "Proxy-Authorization": "x", "Authorization": "Bearer t"])
    let names = Set(signIn.usableHeaders.map { $0.name.lowercased() })
    #expect(names == ["x-token", "authorization"])
    #expect(signIn.usableCookies == "a=1; b=2")
    #expect(DownloadSignIn(cookies: "a=1\nb=2").usableCookies == nil)
    let (url, found) = DownloadSignIn.split(URL(string: "https://me:secret@site.test/file")!)
    #expect(url.absoluteString == "https://site.test/file")
    #expect(found?.user == "me")
    #expect(found?.password == "secret")
  }

  /// Nothing a server could send makes the readers crash, loop or hold on to much.
  @Test func hostileHeaders() throws {
    var generator = SeededGenerator(seed: 7)
    let alphabet = Array("bytes=-,;:/*0123456789 \"'<>\\%W\u{0}\r\nabcdefxyzABC=:;éü\u{202E}")
    for length in [0, 1, 2, 3, 5, 8, 13, 64, 256, 4_096, 20_000] {
      for _ in 0..<40 {
        let text = String((0..<length).map { _ in alphabet[Int(generator.next() % UInt64(alphabet.count))] })
        _ = ContentRange(text)
        _ = EntityTag(text)
        _ = HTTPDate.parse(text)
        _ = ContentDisposition.fileName(text)
        _ = DigestFields.structured(text)
        _ = DigestFields.legacy(text)
        _ = LinkField.parse(text, base: URL(string: "https://files.test/"))
        _ = HTTPText.parameters(text[...])
        _ = RetryAfter.seconds(text)
        _ = DownloadDigest(text: text)
        let headers = ["Content-Range": text, "ETag": text, "Last-Modified": text, "Content-Disposition": text, "Repr-Digest": text, "Link": text, "Content-Type": text]
        if let response = HTTPURLResponse(url: try #require(URL(string: "https://files.test/")), statusCode: 206, httpVersion: "HTTP/1.1", headerFields: headers) {
          let facts = ResponseFacts(response)
          _ = (facts.validator, facts.duplicates, facts.metalinks, facts.size)
        }
      }
    }
  }
}

/// The same numbers every run, so that a failure can be repeated.
struct SeededGenerator: RandomNumberGenerator {
  var state: UInt64
  init(seed: UInt64) { state = seed &+ 0x9E37_79B9_7F4A_7C15 }
  mutating func next() -> UInt64 {
    state &+= 0x9E37_79B9_7F4A_7C15
    var z = state
    z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
    z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
    return z ^ (z >> 31)
  }
}
