import Foundation
import Testing

@testable import DownloadKit

/// Names come from servers, links from pastes and pages, and the first bytes of a file from whoever sent it.
@Suite("Names, kinds and links")
struct NamesAndLinksTests {
  // MARK: Names

  @Test(arguments: [
    ("../../etc/passwd", "passwd"), ("C:\\Windows\\evil.exe", "evil.exe"), ("  .hidden  ", "hidden"), ("report.pdf...", "report.pdf"), ("a/", "a"),
    ("a<b>c:d\"e|f?g*h.txt", "a_b_c_d_e_f_g_h.txt"), ("x\u{0}y\u{7F}z\u{85}.txt", "xyz.txt"), ("tab\there\nnew.txt", "tabherenew.txt"),
    // A character that turns the text around would show this one as "invoiceexe.pdf".
    ("invoice\u{202E}fdp.exe", "invoicefdp.exe"), ("a\u{200B}b\u{2066}c\u{FEFF}.txt", "abc.txt"),
    // A slash that a joining mark makes part of one character, and fillers and spaces that push the real ending away.
    ("a/\u{200D}..", "a_"), ("invoice.pdf\u{3164}\u{3164}   \u{2003}.exe", "invoice.pdf .exe"), ("soft\u{AD}hyphen.txt", "softhyphen.txt"),
    ("CON", "_CON"), ("con.txt", "_con.txt"), ("lpt1.log", "_lpt1.log"), ("Nul", "_Nul"), ("CONSOLE.txt", "CONSOLE.txt"), ("Ünïcødé.zip", "Ünïcødé.zip"),
  ])
  func namesAreCleaned(_ suggested: String, _ expected: String) {
    #expect(DownloadNames.clean(suggested) == expected)
  }

  @Test(arguments: ["", "/", "...", " . ", "\u{200B}\u{202E}", String(repeating: "a", count: 5_000)])
  func namesWithNothingLeft(_ suggested: String) {
    #expect(DownloadNames.clean(suggested) == nil)
  }

  @Test func longNamesKeepTheirEnding() throws {
    let long = try #require(DownloadNames.clean(String(repeating: "a", count: 300) + ".zip"))
    #expect(long.utf8.count == 255)
    #expect(long.hasSuffix("aaa.zip"))
    // Characters of several bytes aren't cut in half.
    let wide = try #require(DownloadNames.clean(String(repeating: "日", count: 100) + ".txt"))
    #expect(wide.utf8.count <= 255)
    #expect(wide.hasSuffix("日.txt"))
  }

  @Test func pathsStayInside() {
    #expect(DownloadNames.cleanPath("Debian/12/netinst.iso") == ["Debian", "12", "netinst.iso"])
    #expect(DownloadNames.cleanPath("a\\b.txt") == ["a", "b.txt"])
    #expect(DownloadNames.cleanPath("/absolute/./path.txt") == ["absolute", "path.txt"])
    #expect(DownloadNames.cleanPath("a/CON/b") == ["a", "_CON", "b"])
    #expect(DownloadNames.cleanPath("../outside.txt") == nil)
    #expect(DownloadNames.cleanPath("a/../../b") == nil)
    #expect(DownloadNames.cleanPath("a/.../b") == nil)
    #expect(DownloadNames.cleanPath("1/2/3/4/5/6/7/8/9") == nil)
    #expect(DownloadNames.cleanPath("") == nil)
  }

  @Test func takenNamesGetNumbers() {
    #expect(DownloadNames.numbered("File.zip", 1) == "File.zip")
    #expect(DownloadNames.numbered("File.zip", 2) == "File 2.zip")
    #expect(DownloadNames.numbered("Archive.tar.gz", 3) == "Archive 3.tar.gz")
    #expect(DownloadNames.numbered("x.TAR.XZ", 2) == "x 2.TAR.XZ")
    #expect(DownloadNames.numbered("README", 2) == "README 2")
    let long = DownloadNames.numbered(String(repeating: "a", count: 251) + ".zip", 12)
    #expect(long.utf8.count == 255)
    #expect(long.hasSuffix("a 12.zip"))
  }

  @Test func endings() {
    #expect(DownloadNames.ending(of: "File.ZIP") == "zip")
    #expect(DownloadNames.ending(of: ".bashrc") == "")
    #expect(DownloadNames.ending(of: "file.") == "")
    #expect(DownloadNames.ending(of: "a.b c") == "")
    #expect(DownloadNames.ending(of: "x.endingthatsfartoolong") == "")
    #expect(DownloadNames.split("Archive.tar.gz").stem == "Archive")
    #expect(DownloadNames.split("Archive.tar.gz").ending == "tar.gz")
    #expect(DownloadNames.split("photo.JPG").ending == "JPG")
    #expect(DownloadNames.split("noending").stem == "noending")
    #expect(DownloadNames.split("noending").ending == "")
  }

  @Test func chosenNames() {
    func choose(person: String? = nil, server: String? = nil, url: String? = nil, original: String? = nil, type: String? = nil) -> String {
      DownloadNames.choose(person: person, server: server, url: url.flatMap { URL(string: $0) }, original: original.flatMap { URL(string: $0) }, type: type)
    }
    // The person's own name is taken as it is, only made safe.
    #expect(choose(person: "My Notes", server: "x.zip", type: "text/plain") == "My Notes")
    #expect(choose(person: "../../cron.d/evil", server: "x.zip") == "evil")
    #expect(choose(server: "report", type: "application/pdf") == "report.pdf")
    #expect(choose(server: "get.php", type: "application/zip") == "get.zip")
    #expect(choose(server: "data.bin", type: "application/zip") == "data.zip")
    // A name's own ending isn't replaced by what the server says it is: that's what the warning about the content is for.
    #expect(choose(server: "image.png", type: "application/zip") == "image.png")
    #expect(choose(url: "https://files.test/get.php?file=report.pdf&x=1") == "report.pdf")
    #expect(choose(url: "https://files.test/download?id=7", type: "application/x-apple-diskimage") == "download.dmg")
    #expect(choose(url: "https://files.test/", original: "https://files.test/dl/setup.dmg") == "setup.dmg")
    #expect(choose(server: "../../evil.sh") == "evil.sh")
    #expect(choose() == "Download")
  }

  @Test func idsMakeSafeFileNames() {
    #expect(DownloadID("abc-123_X").fileName == "abc-123_X")
    for hostile in ["../evil", "", "a/b", "x.json", String(repeating: "a", count: 100), "é"] {
      let name = DownloadID(hostile).fileName
      #expect(name.hasPrefix("download-"))
      #expect(!name.contains("/") && !name.contains("."))
    }
    #expect(DownloadID("../evil").fileName != DownloadID("../evil2").fileName)
  }

  // MARK: What's in a file

  @Test func kindsFromTheFirstBytes() {
    func bytes(_ start: [UInt8]) -> ContentKind? { ContentSniffer.kind(of: Data(start)) }
    func text(_ start: String) -> ContentKind? { ContentSniffer.kind(of: Data(start.utf8)) }
    #expect(text("%PDF-1.7\n") == .document)
    #expect(bytes([0x50, 0x4B, 0x03, 0x04, 0x14]) == .archive)
    #expect(bytes([0x1F, 0x8B, 0x08]) == .archive)
    var tar = [UInt8](repeating: 0, count: 512)
    tar.replaceSubrange(257..<262, with: Array("ustar".utf8))
    #expect(bytes(tar) == .archive)
    #expect(bytes([0x4D, 0x5A, 0x90, 0x00]) == .program)
    #expect(bytes([0xCF, 0xFA, 0xED, 0xFE, 0x0C]) == .program)
    #expect(bytes([0x7F, 0x45, 0x4C, 0x46, 0x02]) == .program)
    #expect(text("#!/bin/sh\necho hi\n") == .program)
    #expect(bytes([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]) == .image)
    #expect(bytes([0xFF, 0xD8, 0xFF, 0xE0]) == .image)
    #expect(bytes([0, 0, 0, 0x18] + Array("ftypheic".utf8)) == .image)
    #expect(bytes([0, 0, 0, 0x18] + Array("ftypmp42".utf8)) == .video)
    #expect(bytes([0, 0, 0, 0x18] + Array("ftypM4A ".utf8)) == .audio)
    #expect(bytes([0x1A, 0x45, 0xDF, 0xA3]) == .video)
    #expect(text("ID3\u{4}\u{0}") == .audio)
    #expect(text("RIFF\u{0}\u{0}\u{0}\u{0}WAVEfmt ") == .audio)
    #expect(text("RIFF\u{0}\u{0}\u{0}\u{0}WEBPVP8 ") == .image)
    #expect(text("d8:announce35:udp://tracker.test:1337/announce") == .torrent)
    #expect(text("d4:infod6:lengthi1ee") == .torrent)
    #expect(text("<!DOCTYPE html><html>") == .webPage)
    #expect(text("\u{FEFF}  \n<html lang=en>") == .webPage)
    #expect(text("<!-- a comment -->") == .webPage)
    #expect(text("<b>bold</b>") == .webPage)
    // "<base" isn't one of the tags browsers go by.
    #expect(text("<base href=x>") == .text)
    #expect(text("hello, world\n") == .text)
    #expect(bytes([0, 1, 2, 3, 0xFF, 0xFE]) == nil)
    #expect(bytes([0x78, 0x01, 0x73, 0x0D]) == nil)
    #expect(bytes([]) == nil)
  }

  @Test func namesThatDontFitWhatsInside() {
    func mismatch(_ name: String, _ bytes: [UInt8]) -> ContentKind? { ContentSniffer.mismatch(name: name, start: Data(bytes)) }
    let page = Array("<!doctype html><title>404 Not Found</title>".utf8)
    let program = [UInt8]([0x4D, 0x5A, 0x90, 0x00])
    let zip = [UInt8]([0x50, 0x4B, 0x03, 0x04])
    // An error page saved under the file's name, and a program that calls itself a document.
    #expect(mismatch("setup.dmg", page) == .webPage)
    #expect(mismatch("movie.mp4", page) == .webPage)
    #expect(mismatch("invoice.pdf", program) == .program)
    #expect(mismatch("photo.jpg", zip) == .archive)
    #expect(mismatch("report.pdf", Array("%PDF-1.4".utf8)) == nil)
    #expect(mismatch("archive.zip", zip) == nil)
    #expect(mismatch("app.apk", zip) == nil)
    #expect(mismatch("book.epub", zip) == nil)
    #expect(mismatch("setup.exe", program) == nil)
    #expect(mismatch("song.mp3", Array("ID3".utf8)) == nil)
    // What can't be told from its start, or has a name that promises nothing, isn't warned about.
    #expect(mismatch("image.dmg", [0x78, 0x01, 0x73, 0x0D]) == nil)
    #expect(mismatch("data.xyz", page) == nil)
    #expect(mismatch("noending", program) == nil)
  }

  @Test func kindsFromEndingsAndTypes() {
    #expect(ContentSniffer.kind(ofEnding: "iso") == .diskImage)
    #expect(ContentSniffer.kind(ofEnding: "msi") == .program)
    #expect(ContentSniffer.kind(ofEnding: "doc") == .document)
    #expect(ContentSniffer.kind(ofEnding: "bin") == nil)
    #expect(ContentSniffer.kind(ofType: "application/zip") == .archive)
    #expect(ContentSniffer.kind(ofType: "TEXT/HTML") == .webPage)
    #expect(ContentSniffer.kind(ofType: "video/mp4") == .video)
    #expect(ContentSniffer.kind(ofType: "application/octet-stream") == nil)
    #expect(ContentKind.allCases.allSatisfy { !$0.label.isEmpty && !$0.title.isEmpty })
  }

  // MARK: Addresses in text

  @Test func addressesInText() {
    let text = """
      Get https://files.test/a.zip, and http://files.test/b.iso.
      (See https://wiki.test/wiki/Swift_(language))
      <a href="https://files.test/c.pdf">c</a> again: https://files.test/a.zip
      magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567&dn=x
      sftp://host.test/home/file.tar.gz ftp://ftp.test/pub/file.txt
      javascript:alert(1) file:///etc/passwd http:// https:///nohost
      """
    #expect(
      DownloadLinks.find(in: text).map(\.absoluteString) == [
        "https://files.test/a.zip", "http://files.test/b.iso", "https://wiki.test/wiki/Swift_(language)", "https://files.test/c.pdf",
        "magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567&dn=x", "sftp://host.test/home/file.tar.gz", "ftp://ftp.test/pub/file.txt",
      ])
  }

  @Test func seriesInText() {
    let found = DownloadLinks.find(in: "https://files.test/p[1-3].jpg and https://files.test/p2.jpg").map(\.absoluteString)
    #expect(found == ["https://files.test/p1.jpg", "https://files.test/p2.jpg", "https://files.test/p3.jpg"])
    let limited = DownloadLinks.find(in: "https://a.test/1 https://a.test/2 https://a.test/3", limit: 2).map(\.absoluteString)
    #expect(limited == ["https://a.test/1", "https://a.test/2"])
    // One word too long to be an address, and far too much text.
    #expect(DownloadLinks.find(in: String(repeating: "https://a.test/", count: 1_000)).isEmpty)
    #expect(DownloadLinks.find(in: String(repeating: "x", count: 5 << 20)).isEmpty)
    // Brackets that close nothing come off, however many there are.
    #expect(DownloadLinks.find(in: "https://a.test/x" + String(repeating: ")", count: 8_000)).map(\.absoluteString) == ["https://a.test/x"])
  }

  @Test func seriesAreWrittenOut() throws {
    #expect(
      DownloadLinks.expand("https://files.test/file[1-3].zip") == [
        "https://files.test/file1.zip", "https://files.test/file2.zip", "https://files.test/file3.zip",
      ])
    let padded = try #require(DownloadLinks.expand("https://files.test/img[001-100].jpg"))
    #expect(padded.count == 100)
    #expect(padded.first == "https://files.test/img001.jpg")
    #expect(padded.last == "https://files.test/img100.jpg")
    #expect(DownloadLinks.expand("https://files.test/[8-10].txt") == ["https://files.test/8.txt", "https://files.test/9.txt", "https://files.test/10.txt"])
    #expect(DownloadLinks.expand("https://files.test/part[a-c].rar")?.map { String($0.suffix(9)) } == ["parta.rar", "partb.rar", "partc.rar"])
    #expect(DownloadLinks.expand("https://files.test/p[0-20:10]") == ["https://files.test/p0", "https://files.test/p10", "https://files.test/p20"])
    #expect(DownloadLinks.expand("https://files.test/{x86,arm64}/app.zip") == ["https://files.test/x86/app.zip", "https://files.test/arm64/app.zip"])
    #expect(
      DownloadLinks.expand("https://files.test/s[1-2]/e[1-3].mkv") == [
        "https://files.test/s1/e1.mkv", "https://files.test/s1/e2.mkv", "https://files.test/s1/e3.mkv", "https://files.test/s2/e1.mkv",
        "https://files.test/s2/e2.mkv", "https://files.test/s2/e3.mkv",
      ])
    // The brackets of an IPv6 address aren't a series.
    #expect(DownloadLinks.expand("http://[2001:db8::1]/f[1-2]") == ["http://[2001:db8::1]/f1", "http://[2001:db8::1]/f2"])
  }

  @Test(arguments: [
    "https://files.test/a.zip", "https://files.test/[]", "https://files.test/[9-1]", "https://files.test/[a-Z]", "https://files.test/[a-5]",
    "https://files.test/[1-5:0]", "https://files.test/[1-99999999999]", "https://files.test/[1-200][1-200]", "https://files.test/{one}",
    "files.test/[1-3]", "https://files.test/[1-3",
  ])
  func notSeries(_ address: String) {
    #expect(DownloadLinks.expand(address) == nil)
  }

  // MARK: Links on pages

  @Test func linksOnAPage() throws {
    let html = """
      <html><head><base href="https://cdn.test/files/"><title><a href="nope.zip">not a link</a></title></head>
      <body>
      <a href="one.zip">First <b>archive</b></a>
      <a href='../two.iso'>Two</a>
      <A HREF=three.pdf>Three</A>
      <a href="one.zip#again">The first again</a>
      <a href="https://user:pw@other.test/four.mp4?x=1">Four</a>
      <a href="page.html">A page</a> <a href="/script.php?id=3">A script</a> <a href="/folder/">A folder</a>
      <a href="javascript:alert(1)">Script</a> <a href="mailto:a@b.test">Mail</a> <a href="data:text/plain,hi">Data</a>
      <img src="pic.png" alt="A picture">
      <video src="clip.webm"></video>
      <a href="magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567&amp;dn=Linux.iso">Magnet</a>
      <script>var s = '<a href="hidden.zip">';</script>
      <!-- <a href="commented.zip"> -->
      <a href="setup&amp;go.exe">Setup</a>
      </body></html>
      """
    let page = PageLinks(html: Data(html.utf8), base: try #require(URL(string: "https://site.test/dir/page")))
    #expect(
      page.links.map(\.url.absoluteString) == [
        "https://cdn.test/files/one.zip", "https://cdn.test/two.iso", "https://cdn.test/files/three.pdf", "https://other.test/four.mp4?x=1",
        "https://cdn.test/files/pic.png", "https://cdn.test/files/clip.webm",
        "magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567&dn=Linux.iso", "https://cdn.test/files/setup&go.exe",
      ])
    #expect(page.links.map(\.name) == ["one.zip", "two.iso", "three.pdf", "four.mp4", "pic.png", "clip.webm", "Linux.iso", "setup&go.exe"])
    #expect(page.links.map(\.text) == ["First archive", "Two", "Three", "Four", "A picture", nil, "Magnet", "Setup"])
    #expect(page.links.map(\.kind) == [.archive, .diskImage, .document, .video, .image, .video, .torrent, .program])
    #expect(page.kinds == [.video, .archive, .diskImage, .document, .image, .program, .torrent])
    #expect(page.links(of: [.video]).map(\.name) == ["four.mp4", "clip.webm"])
  }

  @Test func pagesGiveOnlySoManyLinks() throws {
    let html = (0..<6_000).map { "<a href=f\($0).zip>" }.joined()
    let page = PageLinks(html: Data(html.utf8), base: try #require(URL(string: "https://site.test/")))
    #expect(page.links.count == PageLinks.linkLimit)
  }

  /// Broken and hostile pages end, and give what they give, without reading past their end or going round in circles.
  @Test func hostilePages() throws {
    let base = try #require(URL(string: "https://site.test/"))
    var generator = SeededGenerator(seed: 11)
    let pieces = [
      "<", ">", "<a", " href=", "\"", "'", "=", "/", "</a>", "<script>", "</script>", "<!--", "-->", "&amp;", "&#x", "&#", ";", "x.zip", "\n",
      "<base href=", "<img src=", "</", "<!", "?", "</title", "<title>", "\u{0}", "é", "<area href=", " alt=",
    ]
    for _ in 0..<300 {
      let page = (0..<Int(generator.next() % 400)).map { _ in pieces[Int(generator.next() % UInt64(pieces.count))] }.joined()
      #expect(PageLinks(html: Data(page.utf8), base: base).links.count <= PageLinks.linkLimit)
    }
    for _ in 0..<50 {
      let bytes = (0..<Int(generator.next() % 4_096)).map { _ in UInt8(truncatingIfNeeded: generator.next()) }
      _ = PageLinks(html: Data(bytes), base: base)
    }
    for page in ["<a href=\"unterminated.zip", "<a", "<", "<!--", "<script>", "<a href='x.zip'" + String(repeating: " a=b", count: 1_000) + ">"] {
      _ = PageLinks(html: Data(page.utf8), base: base)
    }
  }

  @Test func characterReferences() {
    #expect(HTMLScanner.decode(Array("&amp;&lt;&#38;&#x26;&bogus;&".utf8)[...]) == "&<&&&bogus;&")
    #expect(HTMLScanner.decode(Array("a&#xD800;b&#99999999999;c".utf8)[...]) == "a&#xD800;b&#99999999999;c")
    #expect(HTMLScanner.decode(Array("plain".utf8)[...]) == "plain")
  }
}
