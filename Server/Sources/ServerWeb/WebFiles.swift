#if os(Android) || os(Linux)
import Crypto
#else
import CryptoKit
#endif
import Foundation

/// The web page's files (Docs/REMOTE.md, "Files"): read once when the server starts, from the folder that's installed as
/// `share/swirl/web`, each with its type and the SHA-256 of its bytes, which is its ETag too; and `/files.json`, the list the
/// service worker checks every file against, so that the page is only ever used whole and as it was installed.
public struct WebFiles: Sendable {
  public struct File: Sendable, Equatable {
    public let path: String
    public let data: Data
    public let type: String
    /// `sha256-<base64>`, as a page's integrity attributes and `/files.json` have it.
    public let hash: String

    public var etag: String { "\"\(hash)\"" }
  }

  public enum Problem: Error, Sendable, Equatable, CustomStringConvertible {
    case missing(String)
    case tooMany
    case tooLarge(String)
    case noPage

    public var description: String {
      switch self {
      case .missing(let folder): "The web page's files aren't in \(folder)."
      case .tooMany: "The web page's folder has more than \(WebFiles.maximumFiles) files."
      case .tooLarge(let path): "\(path) is larger than the web page's files may be."
      case .noPage: "The web page's folder has no index.html."
      }
    }
  }

  /// Only these are served, with their types; text in UTF-8.
  public static let types: [String: String] = [
    "html": "text/html; charset=utf-8", "js": "text/javascript; charset=utf-8", "css": "text/css; charset=utf-8",
    "json": "application/json; charset=utf-8", "webmanifest": "application/manifest+json; charset=utf-8",
    "svg": "image/svg+xml; charset=utf-8", "png": "image/png",
  ]
  static let maximumFiles = 500
  static let maximumFile = 8 << 20
  static let maximumTotal = 32 << 20

  /// By path, such as "/js/app.js".
  public let files: [String: File]
  /// `/files.json`.
  public let manifest: Data
  /// The SHA-256 of the list, in hexadecimal.
  public let version: String

  /// Every file of the folder that the page is made of: not `tests/` and `package.json`, which are only for the page's own
  /// tests, nothing whose name starts with a dot, no links, and only the types above.
  public init(folder: String) throws(Problem) {
    let base = folder.hasSuffix("/") ? String(folder.dropLast()) : folder
    var isFolder: ObjCBool = false
    guard FileManager.default.fileExists(atPath: base, isDirectory: &isFolder), isFolder.boolValue,
      let walker = FileManager.default.enumerator(atPath: base)
    else { throw Problem.missing(folder) }
    let real = URL(fileURLWithPath: base).resolvingSymlinksInPath().path
    var found: [String: Data] = [:]
    var total = 0
    while let relative = walker.nextObject() as? String {
      let full = base + "/" + relative
      // Without following links: the type is the entry's own.
      let type = (try? FileManager.default.attributesOfItem(atPath: full))?[.type] as? FileAttributeType
      let isHidden = relative.split(separator: "/").contains { $0.hasPrefix(".") }
      if type == .typeSymbolicLink || (type == .typeDirectory && (isHidden || relative == "tests")) {
        walker.skipDescendants()
        continue
      }
      guard type == .typeRegular, !isHidden, relative != "package.json", !relative.hasPrefix("tests/"), Self.isServable("/" + relative) else { continue }
      // Nothing from outside the folder, also not through a folder that's a link.
      guard URL(fileURLWithPath: full).resolvingSymlinksInPath().path.hasPrefix(real + "/") else { continue }
      let size = ((try? FileManager.default.attributesOfItem(atPath: full))?[.size] as? NSNumber)?.intValue ?? 0
      guard size <= Self.maximumFile else { throw Problem.tooLarge(relative) }
      guard let data = FileManager.default.contents(atPath: full) else { continue }
      total += data.count
      guard data.count <= Self.maximumFile, total <= Self.maximumTotal else { throw Problem.tooLarge(relative) }
      found["/" + relative] = data
      guard found.count <= Self.maximumFiles else { throw Problem.tooMany }
    }
    guard found["/index.html"] != nil else { throw Problem.noPage }
    self.init(files: found)
  }

  /// The files by path, as they are, for tests and for a folder that was read already.
  public init(files: [String: Data]) {
    var made: [String: File] = [:]
    for (path, data) in files where Self.isServable(path) {
      let type = Self.types[Self.suffix(of: path)] ?? "application/octet-stream"
      made[path] = File(path: path, data: data, type: type, hash: "sha256-" + Data(SHA256.hash(data: data)).base64EncodedString())
    }
    self.files = made
    // Paths and hashes have no characters that JSON escapes, so the text is written as it is, sorted, and always the same.
    let list = made.keys.sorted().map { "\"\($0)\":\"\(made[$0]?.hash ?? "")\"" }.joined(separator: ",")
    let listed = "{" + list + "}"
    version = SHA256.hash(data: Data(listed.utf8)).map { String(format: "%02x", $0) }.joined()
    manifest = Data("{\"files\":\(listed),\"version\":\"\(version)\"}".utf8)
  }

  /// A path the service worker takes and one of the served types: letters, digits, `.`, `_`, `-` and `/`, nothing hidden or going up.
  static func isServable(_ path: String) -> Bool {
    guard path.hasPrefix("/"), path.utf8.count <= 256, !path.contains(".."), !path.contains("//"), !path.contains("/.") else { return false }
    let allowed = path.utf8.allSatisfy { byte in
      switch byte {
      case 0x30...0x39, 0x41...0x5A, 0x61...0x7A, 0x2E, 0x5F, 0x2D, 0x2F: true
      default: false
      }
    }
    return allowed && types[suffix(of: path)] != nil
  }

  static func suffix(of path: String) -> String {
    guard let name = path.split(separator: "/").last, let dot = name.lastIndex(of: ".") else { return "" }
    return String(name[name.index(after: dot)...]).lowercased()
  }

  /// The file for a request's path: `/` is `/index.html`.
  public func file(for path: String) -> File? { files[path == "/" ? "/index.html" : path] }

  /// What browsers may keep: the page itself, the list and the service worker are asked for each time and never kept, so that
  /// a new version is never mixed with an old one; the other files are kept, but checked with their ETag each time.
  public static func cacheControl(for path: String) -> String {
    ["/", "/index.html", "/files.json", "/sw.js"].contains(path) ? "no-store" : "no-cache"
  }

  /// The answer to a `GET` or `HEAD` for one of the page's files: the file with its ETag, `304` when `If-None-Match` names it
  /// already, or nil when it isn't one. `/files.json` is the list.
  public func answer(path: String, ifNoneMatch: String?) -> (status: Int, file: File)? {
    if path == "/files.json" {
      let list = File(path: path, data: manifest, type: Self.types["json"] ?? "application/json", hash: "")
      return (200, list)
    }
    guard let file = file(for: path) else { return nil }
    return (Self.matches(ifNoneMatch, etag: file.etag) ? 304 : 200, file)
  }

  /// Whether `If-None-Match` names this ETag: one of a list, weak or strong, or `*`.
  public static func matches(_ header: String?, etag: String) -> Bool {
    guard let header, header.utf8.count <= 4096 else { return false }
    for item in header.split(separator: ",").prefix(64) {
      var tag = item.trimmingCharacters(in: .whitespaces)
      if tag == "*" { return true }
      if tag.hasPrefix("W/") { tag.removeFirst(2) }
      if tag == etag { return true }
    }
    return false
  }
}
