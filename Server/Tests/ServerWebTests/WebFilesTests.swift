import Crypto
import Foundation
import Testing

@testable import ServerWeb

@Suite("The web page's files and /files.json")
struct WebFilesTests {
  static let page: [String: Data] = [
    "/index.html": Data("<!doctype html><title>Swirl</title>".utf8), "/js/app.js": Data("export {};\n".utf8),
    "/css/swirl.css": Data("body{}".utf8), "/manifest.webmanifest": Data("{}".utf8), "/icons/icon.svg": Data("<svg/>".utf8),
    "/icons/icon-512.png": Data([0x89, 0x50, 0x4E, 0x47]), "/i18n/de.json": Data("{}".utf8),
  ]

  static func hash(_ data: Data) -> String { "sha256-" + Data(SHA256.hash(data: data)).base64EncodedString() }

  @Test("Every file with its type and the SHA-256 of its bytes")
  func files() throws {
    let files = WebFiles(files: Self.page.merging(["/notes.txt": Data("x".utf8), "/../secret.js": Data(), "/.hidden.js": Data()]) { $1 })
    #expect(Set(files.files.keys) == Set(Self.page.keys))
    let app = try #require(files.file(for: "/js/app.js"))
    #expect(app.type == "text/javascript; charset=utf-8")
    #expect(app.hash == Self.hash(Self.page["/js/app.js"]!))
    #expect(app.etag == "\"\(app.hash)\"")
    #expect(files.file(for: "/manifest.webmanifest")?.type == "application/manifest+json; charset=utf-8")
    #expect(files.file(for: "/icons/icon-512.png")?.type == "image/png")
    #expect(files.file(for: "/icons/icon.svg")?.type == "image/svg+xml; charset=utf-8")
    #expect(files.file(for: "/")?.path == "/index.html")
    #expect(files.file(for: "/notes.txt") == nil)
  }

  @Test("/files.json lists every path with its hash, and a version that's the SHA-256 of that list")
  func manifest() throws {
    let files = WebFiles(files: Self.page)
    let object = try #require(try JSONSerialization.jsonObject(with: files.manifest) as? [String: Any])
    let listed = try #require(object["files"] as? [String: String])
    #expect(listed == Self.page.mapValues(Self.hash))
    let text = "{" + Self.page.keys.sorted().map { "\"\($0)\":\"\(Self.hash(Self.page[$0]!))\"" }.joined(separator: ",") + "}"
    let version = SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    #expect(object["version"] as? String == version)
    #expect(files.version == version)
    // The same files always give the same list, and another file another version.
    #expect(WebFiles(files: Self.page).manifest == files.manifest)
    #expect(WebFiles(files: Self.page.merging(["/js/app.js": Data("changed".utf8)]) { $1 }).version != version)
  }

  @Test("Only the page's own kinds of paths")
  func paths() {
    for path in ["/index.html", "/js/screens/add.js", "/i18n/pt-BR.json", "/icons/icon_2.PNG"] { #expect(WebFiles.isServable(path)) }
    for path in ["index.html", "/../x.js", "/a//b.js", "/.well-known/x.json", "/js/.x.js", "/a b.js", "/a%20b.js", "/x.txt", "/x", "/" + String(repeating: "a", count: 300) + ".js"] {
      #expect(!WebFiles.isServable(path))
    }
  }

  @Test("The page itself, the list and the service worker are never kept; the rest is checked each time")
  func caching() {
    for path in ["/", "/index.html", "/files.json", "/sw.js"] { #expect(WebFiles.cacheControl(for: path) == "no-store") }
    for path in ["/js/app.js", "/css/swirl.css", "/icons/icon.svg"] { #expect(WebFiles.cacheControl(for: path) == "no-cache") }
  }

  @Test("If-None-Match: one of a list, weak or strong, or any")
  func etags() {
    let etag = "\"sha256-abc\""
    #expect(WebFiles.matches(etag, etag: etag))
    #expect(WebFiles.matches("W/\(etag)", etag: etag))
    #expect(WebFiles.matches("\"other\", \(etag)", etag: etag))
    #expect(WebFiles.matches("*", etag: etag))
    #expect(!WebFiles.matches(nil, etag: etag))
    #expect(!WebFiles.matches("\"sha256-abd\"", etag: etag))
    #expect(!WebFiles.matches(String(repeating: "\"x\", ", count: 1_000) + etag, etag: etag))
  }

  @Test("Answers: the file, 304 while the browser has it, the list, or nothing")
  func answers() throws {
    let files = WebFiles(files: Self.page)
    let index = try #require(files.answer(path: "/", ifNoneMatch: nil))
    #expect(index.status == 200)
    #expect(index.file.data == Self.page["/index.html"])
    #expect(files.answer(path: "/index.html", ifNoneMatch: index.file.etag)?.status == 304)
    let list = try #require(files.answer(path: "/files.json", ifNoneMatch: "*"))
    #expect(list.status == 200)
    #expect(list.file.data == files.manifest)
    #expect(list.file.type == "application/json; charset=utf-8")
    #expect(files.answer(path: "/missing.js", ifNoneMatch: nil) == nil)
    #expect(files.answer(path: "/api/session", ifNoneMatch: nil) == nil)
  }

  @Test("The folder: without the page's tests, package.json, hidden files and links")
  func folder() throws {
    let base = FileManager.default.temporaryDirectory.appendingPathComponent("swirl-web-\(UUID().uuidString)").path
    let outside = base + "-outside"
    defer {
      try? FileManager.default.removeItem(atPath: base)
      try? FileManager.default.removeItem(atPath: outside)
    }
    func write(_ path: String, _ text: String) throws {
      let full = base + path
      try FileManager.default.createDirectory(atPath: (full as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
      try Data(text.utf8).write(to: URL(fileURLWithPath: full))
    }
    try write("/index.html", "<!doctype html>")
    try write("/js/app.js", "export {};")
    try write("/tests/page.test.js", "test")
    try write("/package.json", "{\"type\":\"module\"}")
    try write("/.eslintrc.json", "{}")
    try write("/js/.cache/x.js", "x")
    try write("/notes.txt", "notes")
    try FileManager.default.createDirectory(atPath: outside, withIntermediateDirectories: true)
    try Data("secret".utf8).write(to: URL(fileURLWithPath: outside + "/secret.js"))
    try FileManager.default.createSymbolicLink(atPath: base + "/linked.js", withDestinationPath: outside + "/secret.js")
    try FileManager.default.createSymbolicLink(atPath: base + "/linked", withDestinationPath: outside)
    let files = try WebFiles(folder: base)
    #expect(Set(files.files.keys) == ["/index.html", "/js/app.js"])
  }

  @Test("A folder without the page says what's wrong")
  func problems() throws {
    let base = FileManager.default.temporaryDirectory.appendingPathComponent("swirl-web-\(UUID().uuidString)").path
    defer { try? FileManager.default.removeItem(atPath: base) }
    #expect(throws: WebFiles.Problem.missing(base)) { try WebFiles(folder: base) }
    try FileManager.default.createDirectory(atPath: base + "/js", withIntermediateDirectories: true)
    try Data("x".utf8).write(to: URL(fileURLWithPath: base + "/js/app.js"))
    #expect(throws: WebFiles.Problem.noPage) { try WebFiles(folder: base) }
  }
}
