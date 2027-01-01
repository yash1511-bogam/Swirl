import Foundation
@testable import DownloadKit

extension DownloadFuzz {
  // MARK: Answers' heads

  /// The head of a server's answer, as web downloads and web seeds read it (ResponseFacts): a status from the first two
  /// bytes, then a field on each line. Whatever the fields say, sizes and ranges are sizes and ranges within what a file
  /// can be, a range lies inside its file, a checksum has its kind's length, a name to save under is safe, a wait is a
  /// wait, and no more mirrors and Metalink files are taken than are tried.
  static func httpAnswer(_ input: Data) throws {
    guard input.count >= 2 else { return }
    let status = 100 + Int(UInt16(input[input.startIndex]) << 8 | UInt16(input[input.startIndex + 1])) % 500
    var fields: [String: String] = [:]
    for line in String(decoding: input.dropFirst(2), as: UTF8.self).split(whereSeparator: \.isNewline).prefix(64) {
      guard let colon = line.firstIndex(of: ":") else { continue }
      fields[String(line[..<colon])] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
    }
    guard let url = URL(string: "https://files.example.org/dir/file.iso"),
      let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: fields)
    else { return }
    let facts = ResponseFacts(response)
    let sizes = 0...DownloadLimits.largestFile
    guard facts.length.map({ sizes.contains($0) }) ?? true, facts.size.map({ sizes.contains($0) }) ?? true else { throw Violation("a size of \(facts.size ?? -1) was taken") }
    if let range = facts.range {
      guard range.range != nil || range.size != nil else { throw Violation("a range of nothing was taken") }
      if let bytes = range.range {
        guard bytes.lowerBound >= 0, !bytes.isEmpty, bytes.upperBound <= (range.size ?? DownloadLimits.largestFile + 1) else {
          throw Violation("the range \(bytes) of \(range.size ?? -1) bytes was taken")
        }
      }
    }
    if let etag = facts.etag, etag.value.utf8.count > 512 || !etag.value.hasPrefix("\"") || !etag.value.hasSuffix("\"") {
      throw Violation("the tag \(etag.value) was taken")
    }
    try check(facts.digests + facts.partDigests)
    if let name = facts.fileName { _ = try safeName(name) }
    if let wait = facts.retryAfter, !wait.isFinite || wait < 0 { throw Violation("a wait of \(wait) s was taken") }
    guard facts.duplicates.count <= 16, facts.metalinks.count <= 2, facts.links.count <= 32 else { throw Violation("\(facts.links.count) links were taken") }
    if let validator = facts.validator {
      guard validator.etag != nil || validator.lastModified != nil, validator.isSame(as: validator) else { throw Violation("a validator that proves nothing was taken") }
      if let date = validator.lastModified, HTTPDate.parse(HTTPDate.format(date)).map({ abs($0.timeIntervalSince(date)) < 1 }) != true {
        throw Violation("\(date) doesn't read back once written as HTTP writes dates")
      }
    }
    _ = (facts.isSuccess, facts.isRedirect, WebRangeLoader.problem(facts, host: "files.example.org"))
  }

  /// A name to save a file under, as DownloadNames makes it: no folders, nothing that controls or turns text around, no dot
  /// in front, and not too long.
  @discardableResult
  static func safeName(_ suggested: String) throws -> String? {
    guard let name = DownloadNames.clean(suggested) else { return nil }
    guard isSafe(name) else { throw Violation("\"\(suggested)\" was made the name \"\(name)\"") }
    return name
  }

  static func isSafe(_ name: String) -> Bool {
    !name.isEmpty && name.utf8.count <= 255 && !name.contains("/") && !name.contains("\\") && !name.hasPrefix(".") && !name.hasSuffix(".")
      && !name.unicodeScalars.contains(where: { $0.properties.generalCategory == .control || $0.properties.isBidiControl })
  }

  static var answerSeeds: [Data] {
    func head(_ status: Int, _ lines: [String]) -> Data { Data([UInt8((status - 100) >> 8), UInt8((status - 100) & 0xFF)]) + Data(lines.joined(separator: "\n").utf8) }
    return [
      head(206, [
        "Content-Range: bytes 0-499/1234", "Content-Length: 500", "ETag: \"abc\"", "Last-Modified: Sun, 06 Nov 1994 08:49:37 GMT",
        "Date: Sun, 06 Nov 1994 08:49:39 GMT", "Content-Digest: sha-256=:47DEQpj8HBSa+/TImW+5JCeuQeRkm5NMpJWZG3hSuFU=:",
      ]),
      head(200, [
        "Content-Disposition: attachment; filename*=UTF-8''photo%E2%80%AEgpj.exe; filename=\"../../evil\"", "Content-Length: 99999999999999999999",
        "Repr-Digest: sha-512=:AAAA:, sha-256=::", "Digest: SHA-256=47DEQpj8HBSa+/TImW+5JCeuQeRkm5NMpJWZG3hSuFU=, MD5=1B2M2Y8AsgTpgAmY7PhCfg==",
        "Content-MD5: 1B2M2Y8AsgTpgAmY7PhCfg==", "Accept-Ranges: bytes",
        "Link: <https://mirror.example/f>; rel=duplicate; pri=1; geo=de, <f.meta4>; rel=describedby; type=\"application/metalink4+xml\"",
      ]),
      head(416, ["Content-Range: bytes */1234", "Retry-After: Wed, 21 Oct 2015 07:28:00 GMT"]),
      head(503, ["Retry-After: 120", "ETag: W/\"weak\"", "Content-Encoding: gzip", "Content-Type: text/html; charset=utf-8"]),
      head(302, ["Location: /elsewhere", "WWW-Authenticate: Basic realm=\"x\"", "Content-Range: bytes 5-4/10"]),
    ]
  }

  // MARK: Pages and pasted text

  /// A page that's looked through for files, and the same bytes as text that's pasted or dropped, with numbered series
  /// written out, and as a path to save under. Every link is an address of a kind that's loaded, with a safe name, each
  /// once, and no more than are taken; a series makes no more addresses than its limit; and a path stays inside its folder.
  static func pageLinks(_ input: Data) throws {
    guard let base = URL(string: "https://example.org/files/index.html") else { return }
    let page = PageLinks(html: input, base: base)
    guard page.links.count <= PageLinks.linkLimit, Set(page.links.map(\.url.absoluteString)).count == page.links.count else {
      throw Violation("\(page.links.count) links were taken from a page")
    }
    for link in page.links {
      let scheme = link.url.scheme?.lowercased() ?? ""
      guard ["http", "https", "ftp", "ftps", "sftp", "magnet"].contains(scheme), link.url.user == nil, link.url.password == nil, link.url.fragment == nil || scheme == "magnet"
      else { throw Violation("\(link.url) was taken from a page") }
      guard link.name == "magnet" || isSafe(link.name) else { throw Violation("a link's name \(link.name) isn't safe") }
    }
    _ = page.kinds
    let text = String(decoding: input, as: UTF8.self)
    let found = DownloadLinks.find(in: text, limit: 500)
    guard found.count <= 500, Set(found.map(\.absoluteString)).count == found.count else { throw Violation("\(found.count) addresses were found in a text") }
    for token in DownloadLinks.tokens(in: text).prefix(16) {
      if let series = DownloadLinks.expand(token, limit: 300), series.count > 300 { throw Violation("a series made \(series.count) addresses") }
    }
    for line in text.split(whereSeparator: \.isNewline).prefix(16) {
      guard let parts = DownloadNames.cleanPath(String(line)) else { continue }
      guard !parts.isEmpty, parts.count <= 8, !parts.contains(".."), !parts.contains(".") else { throw Violation("\(line) was made the path \(parts)") }
      for part in parts { _ = try safeName(part) }
      _ = try safeName(String(line))
    }
  }

  static var pageSeeds: [Data] {
    [
      """
      <html><head><base href="https://cdn.example.org/pub/"></head><body><a href="debian.iso">Debian</a> <a href='../up/notes.txt'>notes</a>
      <a href=https://user:pass@example.org/a.zip#frag>a</a><img src="pic.jpg" alt="x"><video src="film.mp4"></video><a href="page.php">page</a>
      <a href="magnet:?xt=urn:btih:c12fe1c06bba254a9dc9f519b335aa7c1367a88a&dn=Sintel%E2%80%AE4pm.exe">magnet</a><a href="javascript:alert(1)">x</a>
      <!-- <a href="hidden.zip"> --><script>var a = "<a href='script.zip'>";</script><area href="map.tar.gz" alt="map"><a href="CON.txt">con</a></body></html>
      """,
      "Look: https://example.org/file[001-100].zip and http://example.org/{a,b,c}/x[a-c].bin, ftp://ftp.example.org/pub/x.iso.\nDebian/../netinst.iso\nphoto\u{202E}gpj.exe",
      "https://example.org/x[0-99999999:1].bin https://example.org/[1-9][1-9][1-9][1-9][1-9].a <a href=\"x.iso\"",
    ].map { Data($0.utf8) }
  }

  // MARK: Files' first bytes and links' hosts

  /// The start of a file, as ContentSniffer reads it to warn about a name that doesn't fit what's inside: whatever the bytes,
  /// they're one kind or none, the same one every time, and a warning names the kind that was found.
  static func fileStart(_ input: Data) throws {
    let kind = ContentSniffer.kind(of: input)
    guard ContentSniffer.kind(of: input) == kind else { throw Violation("the same bytes were read as two kinds") }
    for name in ["setup.dmg", "invoice.pdf", "photo.jpg", "archive.zip", "page.html", "noending"] {
      if let found = ContentSniffer.mismatch(name: name, start: input), found != kind {
        throw Violation("\(name) was said to hold \(found.rawValue), but its bytes are \(kind?.rawValue ?? "nothing")")
      }
    }
    _ = ContentSniffer.isWebPage([UInt8](input.prefix(ContentSniffer.window)))
  }

  static var startSeeds: [Data] {
    [
      Data("%PDF-1.7\n".utf8), Data([0x50, 0x4B, 0x03, 0x04, 0x14, 0x00]), Data([0x4D, 0x5A, 0x90, 0x00]), Data("<!doctype html><title>404</title>".utf8),
      Data([0, 0, 0, 0x18] + Array("ftypheic".utf8)), Data("d8:announce4:x.yz4:infod4:name1:xee".utf8), Data("\u{FEFF} <b>".utf8),
    ]
  }

  /// A link's host, as AddressGuard reads it before anything is sent: a number is 4 or 16 bytes, which read back the same once
  /// written out, and the IPv6 form of an IPv4 address is judged as that address.
  static func linkHost(_ input: Data) throws {
    let text = String(decoding: input.prefix(256), as: UTF8.self)
    if let address = IPAddress(text) {
      guard address.bytes.count == 4 || address.bytes.count == 16 else { throw Violation("\(text) was read as \(address.bytes.count) bytes") }
      guard IPAddress(address.description)?.bytes == address.bytes else { throw Violation("\(text) doesn't read back as \(address)") }
      guard address.hasZone || address.isPublic == address.unmapped.isPublic else { throw Violation("\(text) and its IPv4 form were judged apart") }
    } else if !IPAddress.looksNumeric(text) {
      _ = AddressRules.isLocalName(text)
    }
    if let url = URL(string: "http://" + text + "/file.zip") { _ = (AddressRules.host(of: url), LinkFacts.likelyName(of: url), VideoSites.contains(url)) }
  }

  static var hostSeeds: [Data] {
    ["127.1", "0x7f.0.0.1", "0177.0.0.01", "2130706433", "[::ffff:127.0.0.1]", "fe80::1%en0", "64:ff9b::a00:1", "1.2.3.999", "printer.local", "files.example.org"]
      .map { Data($0.utf8) }
  }
}
