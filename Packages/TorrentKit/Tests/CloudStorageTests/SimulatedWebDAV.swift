import CryptoKit
import Foundation
import Synchronization
@testable import CloudStorage

/// A WebDAV server the way RFC 4918 describes it, with files in memory: Nextcloud's, with what it says about itself, its
/// uploads in parts and the checksums it works out when it's asked to, or a plain one like a NAS's. Its `faults` make it do
/// what a faulty server would.
final class SimulatedWebDAV: SimulatedServices.Service {
  enum Style: Sendable { case nextcloud, plain }

  static let user = "alice"
  static let password = "secret"
  static let realm = "Simulated"
  static let nonce = "dcd98b7102dd2f0e8b11d0f600bfb0c093"

  let host: String
  let style: Style
  let faults = Faults()
  /// Asks for Digest instead of Basic.
  let usesDigest: Bool
  /// Takes `If-None-Match` on PUT as if it weren't there, as nginx does.
  let ignoresConditions: Bool
  /// Makes every public link end after at most so many days, as Nextcloud's "Enforce expiration date" does.
  let mostLinkDays: Int?

  private struct File {
    var data: Data
    var modified: Date
  }
  /// A public link of Nextcloud's sharing API, and the day it ends on.
  struct Share: Sendable, Equatable {
    var path: String
    var expiration: String?
    var url: String
  }
  private struct State {
    var files: [String: File] = [:]
    var folders: Set<String> = [""]
    var uploads: [String: [String: Data]] = [:]
    var shares: [Share] = []
  }
  private let state = Mutex(State())

  init(host: String, style: Style, usesDigest: Bool = false, ignoresConditions: Bool = false, mostLinkDays: Int? = nil) {
    self.host = host
    self.style = style
    self.usesDigest = usesDigest
    self.ignoresConditions = ignoresConditions
    self.mostLinkDays = mostLinkDays
  }

  var shares: [Share] { state.withLock { $0.shares } }

  /// Where files are, from the server's top.
  private var root: String { style == .nextcloud ? "remote.php/dav/files/\(Self.user)" : "dav" }
  private var uploads: String { "remote.php/dav/uploads/\(Self.user)" }

  /// Saves a file the way someone else would, without Swirl.
  func put(_ path: String, _ data: Data) {
    state.withLock { state in
      var folder = CloudPath.parent(path)
      while !folder.isEmpty {
        state.folders.insert(folder)
        folder = CloudPath.parent(folder)
      }
      state.files[path] = File(data: data, modified: .now)
    }
  }

  func file(_ path: String) -> Data? { state.withLock { $0.files[path]?.data } }
  var names: [String] { state.withLock { Array($0.files.keys) + Array($0.folders) }.sorted() }
  var unfinishedUploads: Int { state.withLock { $0.uploads.count } }

  func answer(_ call: SimulatedServices.Call) -> SimulatedServices.Answer {
    let path = Self.trimmed(call.path)
    if style == .nextcloud, path == "status.php" {
      return .json(["installed": true, "maintenance": false, "version": "29.0.0.1", "versionstring": "29.0.0", "productname": "Nextcloud"])
    }
    guard isSignedIn(call) else {
      let challenge = usesDigest ? "Digest realm=\"\(Self.realm)\", nonce=\"\(Self.nonce)\", qop=\"auth\", algorithm=MD5" : "Basic realm=\"\(Self.realm)\""
      return .init(status: 401, headers: ["WWW-Authenticate": challenge])
    }
    if style == .nextcloud {
      if path == "ocs/v2.php/cloud/capabilities" {
        var capabilities: [String: Any] = ["dav": ["chunking": "1.0"], "files": ["undelete": true]]
        if let days = mostLinkDays { capabilities["files_sharing"] = ["public": ["expire_date": ["enabled": true, "days": "\(days)", "enforced": true]]] }
        return .json(["ocs": ["meta": ["status": "ok"], "data": ["capabilities": capabilities]]])
      }
      if path == "ocs/v2.php/apps/files_sharing/api/v1/shares" {
        return state.withLock { state in
          func entry(_ share: Share) -> [String: Any] {
            var entry: [String: Any] = ["share_type": 3, "path": share.path, "url": share.url, "expiration": NSNull()]
            if let day = share.expiration { entry["expiration"] = day + " 00:00:00" }
            return entry
          }
          if call.method == "GET" { return .json(["ocs": ["meta": ["status": "ok"], "data": state.shares.filter { $0.path == call.query["path"] }.map(entry)]]) }
          let form = call.form
          guard call.method == "POST", call["OCS-APIRequest"] == "true", let target = form["path"], form["shareType"] == "3", form["permissions"] == "1" else {
            return .json(["ocs": ["meta": ["status": "failure", "statuscode": 400]]], 400)
          }
          if let day = form["expireDate"], day.wholeMatch(of: /\d{4}-\d{2}-\d{2}/) == nil { return .json(["ocs": ["meta": ["status": "failure", "statuscode": 400]]], 400) }
          let share = Share(path: target, expiration: form["expireDate"], url: "https://\(host)/s/link\(state.shares.count + 1)")
          state.shares.append(share)
          return .json(["ocs": ["meta": ["status": "ok"], "data": entry(share)]])
        }
      }
      if path == "remote.php/dav", call.method == "PROPFIND" {
        return .xml(
          """
          <?xml version="1.0"?><d:multistatus xmlns:d="DAV:"><d:response><d:href>/remote.php/dav/</d:href><d:propstat><d:prop>\
          <d:current-user-principal><d:href>/remote.php/dav/principals/users/\(Self.user)/</d:href></d:current-user-principal></d:prop>\
          <d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response></d:multistatus>
          """, 207)
      }
      if path == "remote.php/dav", call.method == "SEARCH" { return search(call) }
      if let rest = Self.strip(path, uploads) { return upload(call, rest) }
    }
    guard let rest = Self.strip(path, root) else { return .init(status: 404) }
    return files(call, rest)
  }

  // MARK: Files

  private func files(_ call: SimulatedServices.Call, _ path: String) -> SimulatedServices.Answer {
    switch call.method {
    case "PROPFIND": return propfind(path, depth: call["Depth"])
    case "GET":
      guard let file = state.withLock({ $0.files[path] }) else { return .init(status: 404) }
      return .file(file.data, call["Range"])
    case "PUT":
      if faults.happens(.deniesAccess) { return .init(status: 403) }
      // Nextcloud keeps such names for its own files that are on their way.
      if style == .nextcloud, path.hasSuffix(".part") { return .init(status: 403) }
      // A body that ended early, as when the upload was given up, isn't kept.
      if let length = Int(call["Content-Length"]), length != call.body.count { return .init(status: 400) }
      let kept = faults.cut(faults.kept(call.body))
      return state.withLock { state in
        guard state.folders.contains(CloudPath.parent(path)) else { return .init(status: 409) }
        guard !state.folders.contains(path) else { return .init(status: 405) }
        if call["If-None-Match"] == "*", state.files[path] != nil, !ignoresConditions { return .init(status: 412) }
        let isNew = state.files[path] == nil
        state.files[path] = File(data: kept, modified: .now)
        return .init(status: isNew ? 201 : 204, headers: hashed(call, kept))
      }
    case "MKCOL":
      return state.withLock { state in
        if state.folders.contains(path) || state.files[path] != nil { return .init(status: 405) }
        guard state.folders.contains(CloudPath.parent(path)) else { return .init(status: 409) }
        state.folders.insert(path)
        return .init(status: 201)
      }
    case "DELETE":
      return state.withLock { state in
        if state.files.removeValue(forKey: path) != nil { return .init(status: 204) }
        guard !path.isEmpty, state.folders.contains(path) else { return .init(status: 404) }
        state.folders = state.folders.filter { $0 != path && !$0.hasPrefix(path + "/") }
        state.files = state.files.filter { !$0.key.hasPrefix(path + "/") }
        return .init(status: 204)
      }
    case "MOVE", "COPY":
      guard let destination = destination(call) else { return .init(status: 400) }
      let isMove = call.method == "MOVE", overwrites = call["Overwrite"].uppercased() != "F"
      return state.withLock { state in
        let isFolder = state.folders.contains(path)
        guard !path.isEmpty, isFolder || state.files[path] != nil else { return .init(status: 404) }
        guard state.folders.contains(CloudPath.parent(destination)) else { return .init(status: 409) }
        let exists = state.folders.contains(destination) || state.files[destination] != nil
        if exists, !overwrites { return .init(status: 412) }
        if isFolder {
          let folders = state.folders.filter { $0 == path || $0.hasPrefix(path + "/") }
          let files = state.files.filter { $0.key.hasPrefix(path + "/") }
          if isMove {
            state.folders.subtract(folders)
            for key in files.keys { state.files[key] = nil }
          }
          for folder in folders { state.folders.insert(destination + folder.dropFirst(path.count)) }
          for (key, file) in files { state.files[destination + key.dropFirst(path.count)] = file }
        } else if let file = state.files[path] {
          if isMove { state.files[path] = nil }
          state.files[destination] = file
        }
        return .init(status: exists ? 204 : 201)
      }
    default:
      return .init(status: 405)
    }
  }

  private func propfind(_ path: String, depth: String) -> SimulatedServices.Answer {
    state.withLock { state in
      let isFolder = state.folders.contains(path)
      guard isFolder || state.files[path] != nil else { return .init(status: 404) }
      var entries = [entry(path, state)]
      if isFolder, depth == "1" {
        let inside = Array(state.folders.filter { !$0.isEmpty && $0 != path && CloudPath.parent($0) == path }) + state.files.keys.filter { CloudPath.parent($0) == path }
        entries += inside.sorted().map { entry($0, state) }
      }
      let body = entries.joined()
      return .xml(
        "<?xml version=\"1.0\" encoding=\"utf-8\"?>\n<d:multistatus xmlns:d=\"DAV:\" xmlns:oc=\"http://owncloud.org/ns\" xmlns:s=\"http://sabredav.org/ns\">\(body)</d:multistatus>",
        207)
    }
  }

  /// One response, with a second propstat for what it doesn't have, as servers write them.
  private func entry(_ path: String, _ state: State) -> String {
    let isFolder = state.folders.contains(path)
    let escaped = path.split(separator: "/").map { CloudPath.escape(String($0), keepingSlashes: false) }.joined(separator: "/")
    let href = "/" + root + "/" + escaped + (isFolder && !path.isEmpty ? "/" : "")
    var properties = "<d:resourcetype>\(isFolder ? "<d:collection/>" : "")</d:resourcetype>"
    let modified = isFolder ? Date(timeIntervalSince1970: 1_700_000_000) : state.files[path]?.modified ?? .now
    properties += "<d:getlastmodified>\(Self.httpDate(modified))</d:getlastmodified><oc:fileid>\(abs(path.hashValue % 100_000))</oc:fileid>"
    if let file = state.files[path] { properties += "<d:getcontentlength>\(file.data.count)</d:getcontentlength>" }
    if isFolder {
      let used = state.files.values.reduce(0) { $0 + $1.data.count }
      properties += "<d:quota-used-bytes>\(used)</d:quota-used-bytes><d:quota-available-bytes>\(1_000_000_000 - used)</d:quota-available-bytes>"
    }
    return """
      <d:response><d:href>\(href)</d:href><d:propstat><d:prop>\(properties)</d:prop>\
      <d:status>HTTP/1.1 200 OK</d:status></d:propstat><d:propstat><d:prop><oc:size/></d:prop><d:status>HTTP/1.1 404 Not Found</d:status>\
      </d:propstat></d:response>
      """
  }

  // MARK: Uploads in parts

  private func upload(_ call: SimulatedServices.Call, _ rest: String) -> SimulatedServices.Answer {
    let parts = rest.split(separator: "/").map(String.init)
    guard let id = parts.first else {
      guard call.method == "PROPFIND" else { return .init(status: 405) }
      let ids = state.withLock { Array($0.uploads.keys) }.sorted()
      let entries = ([""] + ids).map { id in
        "<d:response><d:href>/\(uploads)/\(id.isEmpty ? "" : id + "/")</d:href><d:propstat><d:prop><d:resourcetype><d:collection/></d:resourcetype>"
          + "<d:getlastmodified>\(Self.httpDate(.now))</d:getlastmodified></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>"
      }
      return .xml("<d:multistatus xmlns:d=\"DAV:\">\(entries.joined())</d:multistatus>", 207)
    }
    switch (call.method, parts.count) {
    case ("MKCOL", 1):
      guard !call["Destination"].isEmpty else { return .init(status: 400) }
      return state.withLock { state in
        guard state.uploads[id] == nil else { return .init(status: 405) }
        state.uploads[id] = [:]
        return .init(status: 201)
      }
    case ("DELETE", 1):
      return state.withLock { $0.uploads.removeValue(forKey: id) == nil ? .init(status: 404) : .init(status: 204) }
    case ("PROPFIND", 1):
      return state.withLock { $0.uploads[id] == nil ? .init(status: 404) : .xml("<d:multistatus xmlns:d=\"DAV:\"/>", 207) }
    case ("PUT", 2):
      guard let number = Int(parts[1]), (1...10_000).contains(number), !call["Destination"].isEmpty else { return .init(status: 400) }
      if faults.happens(.deniesAccess) { return .init(status: 403) }
      let kept = faults.kept(call.body)
      return state.withLock { state in
        guard state.uploads[id] != nil else { return .init(status: 404) }
        state.uploads[id]?[parts[1]] = kept
        return .init(status: 201, headers: hashed(call, kept))
      }
    case ("MOVE", 2) where parts[1] == ".file":
      guard let destination = destination(call) else { return .init(status: 400) }
      return state.withLock { state in
        guard let chunks = state.uploads[id] else { return .init(status: 404) }
        let data = faults.used(chunks.sorted { $0.key < $1.key }.map { $0.value }).reduce(Data(), +)
        // Nextcloud checks that the parts add up to what the upload said.
        if let total = Int(call["OC-Total-Length"]), total != data.count {
          return .xml(
            "<d:error xmlns:d=\"DAV:\" xmlns:s=\"http://sabredav.org/ns\"><s:exception>Sabre\\DAV\\Exception\\BadRequest</s:exception>"
              + "<s:message>Chunks on server do not sum up to \(total) but to \(data.count) bytes</s:message></d:error>", 400)
        }
        guard state.folders.contains(CloudPath.parent(destination)) else { return .init(status: 409) }
        if call["Overwrite"].uppercased() == "F", state.files[destination] != nil || state.folders.contains(destination) { return .init(status: 412) }
        let kept = faults.cut(data)
        state.files[destination] = File(data: kept, modified: .now)
        state.uploads[id] = nil
        return .init(status: 201, headers: hashed(call, kept))
      }
    default:
      return .init(status: 405)
    }
  }

  // MARK: Searching

  private func search(_ call: SimulatedServices.Call) -> SimulatedServices.Answer {
    let body = String(decoding: call.body, as: UTF8.self)
    guard let literal = body.firstMatch(of: /<d:literal>%(.*)%<\/d:literal>/)?.1.lowercased(),
      let scope = body.firstMatch(of: /<d:href>\/files\/[^\/<]+\/?([^<]*)<\/d:href>/)?.1
    else { return .init(status: 400) }
    let folder = String(scope)
    return state.withLock { state in
      let all = Array(state.files.keys) + Array(state.folders.filter { !$0.isEmpty })
      let found = all.filter { (folder.isEmpty || $0.hasPrefix(folder + "/")) && CloudPath.name($0).lowercased().contains(literal) }.sorted()
      return .xml("<d:multistatus xmlns:d=\"DAV:\" xmlns:oc=\"http://owncloud.org/ns\">\(found.map { entry($0, state) }.joined())</d:multistatus>", 207)
    }
  }

  // MARK: Parts of answers

  private func isSignedIn(_ call: SimulatedServices.Call) -> Bool {
    let header = call["Authorization"]
    guard usesDigest else { return header == "Basic " + Data("\(Self.user):\(Self.password)".utf8).base64EncodedString() }
    guard let digest = WebDAVSignIn.challenges(header).first(where: { $0.scheme == "digest" })?.parameters, digest["username"] == Self.user,
      digest["realm"] == Self.realm, digest["nonce"] == Self.nonce, digest["qop"] == "auth", let uri = digest["uri"], let count = digest["nc"],
      let cnonce = digest["cnonce"], uri == WebDAVSignIn.target(of: call.url)
    else { return false }
    let first = hexMD5(Data("\(Self.user):\(Self.realm):\(Self.password)".utf8)), second = hexMD5(Data("\(call.method):\(uri)".utf8))
    return digest["response"] == hexMD5(Data("\(first):\(Self.nonce):\(count):\(cnonce):auth:\(second)".utf8))
  }

  /// What Nextcloud says about what it got when it's asked to (`X-Hash`).
  private func hashed(_ call: SimulatedServices.Call, _ data: Data) -> [String: String] {
    guard style == .nextcloud, call["X-Hash"] == "sha256" else { return [:] }
    return ["X-Hash-SHA256": digestSHA256(data).hexString]
  }

  private func destination(_ call: SimulatedServices.Call) -> String? {
    guard let url = URL(string: call["Destination"]), url.host() == host else { return nil }
    return Self.strip(Self.trimmed(String(url.path(percentEncoded: false).dropFirst())), root)
  }

  private static func trimmed(_ path: String) -> String { path.hasSuffix("/") ? String(path.dropLast()) : path }

  /// What's after a prefix of a path, or nil if it isn't there.
  private static func strip(_ path: String, _ prefix: String) -> String? {
    if path == prefix { return "" }
    guard path.hasPrefix(prefix + "/") else { return nil }
    return trimmed(String(path.dropFirst(prefix.count + 1)))
  }

  static func httpDate(_ date: Date) -> String {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.timeZone = TimeZone(secondsFromGMT: 0)
    formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
    return formatter.string(from: date)
  }
}
