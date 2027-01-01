import Foundation
import RemoteKit
import ServerCore

/// What the listener does with a request once its head has come.
public enum Opening: Sendable {
  /// An answer at once, without reading a body.
  case answer(HTTPResponse)
  /// Read a body of at most `limit` bytes, then hand the request to `handle` with the admission.
  case read(limit: Int, admission: Admission)
}

/// Who a request is from, once the interface let it in.
public struct Admission: Sendable, Equatable {
  /// The address of the client: the connection's own, or what a trusted proxy said.
  public var client: String
  public var isEncrypted: Bool
  /// qBittorrent's session, by its SID.
  public var session: String?

  public init(client: String, isEncrypted: Bool, session: String? = nil) {
    self.client = client
    self.isEncrypted = isEncrypted
    self.session = session
  }
}

/// One of the interfaces, as the listener drives it.
public protocol CompatibilityInterface: Actor {
  var kind: CompatibilitySettings.Kind { get }
  /// Decides about a request from its head alone, before anything else is read.
  func open(_ head: HTTPRequestHead, peer: String) async -> Opening
  /// Answers a request that `open` let in.
  func handle(_ request: HTTPRequest, admission: Admission) async -> HTTPResponse
}

/// The largest body that a program may send once it signed in, such as a torrent file in base64 or a form of several files.
let largestBody = 16 << 20
/// The seconds since 1970, for dates and for waits. The interfaces take another clock in tests.
public func wallClock() -> Double { Date().timeIntervalSince1970 }

/// What both interfaces do the same way.
enum Common {
  /// The details of transfers, at most eight at a time, for the fields that only details have.
  static func details(_ ids: [String], access: EngineAccess) async -> [String: [String: JSONValue]] {
    var result: [String: [String: JSONValue]] = [:]
    var queue = ids[...]
    await withTaskGroup(of: (String, [String: JSONValue]?).self) { group in
      func next() {
        guard let id = queue.popFirst() else { return }
        group.addTask { (id, (try? await access.call("torrent.details", ["id": .string(id)]))?.objectValue) }
      }
      for _ in 0..<8 { next() }
      for await (id, details) in group {
        if let details { result[id] = details }
        next()
      }
    }
    return result
  }

  /// A file's name as Transmission and qBittorrent show it: inside the torrent's folder, unless it's a torrent of one file.
  static func fileName(_ file: [String: JSONValue], transfer: Transfer, count: Int) -> String {
    let path = file["path"]?.arrayValue?.compactMap(\.stringValue) ?? []
    if count == 1, path.count == 1 { return path[0] }
    return ([transfer.name] + path).joined(separator: "/")
  }

  static func files(_ details: [String: JSONValue]) -> [[String: JSONValue]] {
    (details["files"]?.arrayValue ?? []).compactMap(\.objectValue).sorted { ($0["index"]?.intValue ?? 0) < ($1["index"]?.intValue ?? 0) }
  }

  /// The MIME type of most of a torrent's bytes, by the endings of its files.
  static func mimeType(_ files: [[String: JSONValue]]) -> String {
    var bytes: [String: Int64] = [:]
    for file in files {
      let name = file["path"]?.arrayValue?.last?.stringValue ?? ""
      let ending = name.split(separator: ".").last.map { $0.lowercased() } ?? ""
      let type: String =
        switch ending {
        case "mkv", "mp4", "m4v", "avi", "mov", "webm", "ts", "wmv", "mpg", "mpeg": "video"
        case "mp3", "flac", "m4a", "aac", "ogg", "opus", "wav", "alac": "audio"
        case "jpg", "jpeg", "png", "gif", "webp", "heic": "image"
        case "txt", "nfo", "srt", "md": "text"
        default: "application"
        }
      bytes[type, default: 0] += (file["length"]?.doubleValue).map { Int64($0) } ?? 0
    }
    guard let best = bytes.max(by: { $0.value < $1.value })?.key else { return "" }
    return best == "application" ? "application/octet-stream" : "\(best)/*"
  }

  /// Every tracker of a transfer's details, in tier order.
  static func trackers(_ details: [String: JSONValue]) -> [[String: JSONValue]] {
    (details["trackers"]?.arrayValue ?? []).compactMap(\.objectValue).sorted {
      ($0["tier"]?.intValue ?? 0, $0["url"]?.stringValue ?? "") < ($1["tier"]?.intValue ?? 0, $1["url"]?.stringValue ?? "")
    }
  }

  /// Moves transfers in the queue by a step, as both interfaces' "up", "down", "top" and "bottom" do.
  static func move(_ chosen: [Transfer], among all: [Transfer], _ step: String, access: EngineAccess) async throws(Refusal) {
    let ids = chosen.sorted { $0.queuePosition < $1.queuePosition }.map(\.id)
    guard !ids.isEmpty else { return }
    switch step {
    case "top": try await access.call("torrent.moveInQueue", ["ids": .array(ids.map(JSONValue.string)), "to": 0])
    case "bottom": try await access.call("torrent.moveInQueue", ["ids": .array(ids.map(JSONValue.string)), "to": .whole(all.count)])
    case "up":
      var order = all.map(\.id)
      for id in ids {
        guard let index = order.firstIndex(of: id), index > 0 else { continue }
        order.swapAt(index, index - 1)
        try await access.call("torrent.moveInQueue", ["ids": [.string(id)], "to": .whole(index - 1)])
      }
    default:
      var order = all.map(\.id)
      for id in ids.reversed() {
        guard let index = order.firstIndex(of: id), index < order.count - 1 else { continue }
        order.swapAt(index, index + 1)
        try await access.call("torrent.moveInQueue", ["ids": [.string(id)], "to": .whole(index + 1)])
      }
    }
  }

  /// A magnet link's name, from its `dn`.
  static func magnetName(_ link: String) -> String? {
    guard let components = URLComponents(string: link) else { return nil }
    return components.queryItems?.first { $0.name == "dn" }?.value
  }

  /// A setting from the `settings` state, or from `settings.get` before the first one came.
  static func settings(_ access: EngineAccess) async -> [String: JSONValue] {
    let state = await access.state("settings")
    if !state.isEmpty { return state }
    return (try? await access.call("settings.get"))?.objectValue ?? [:]
  }

  /// The categories, from their state or from `category.list`.
  static func categories(_ access: EngineAccess) async -> [[String: JSONValue]] {
    var state = await access.state("categories")
    if state.isEmpty { state = (try? await access.call("category.list"))?.objectValue ?? [:] }
    return (state["settings"]?["categories"]?.arrayValue ?? []).compactMap(\.objectValue)
  }

  /// The folder of a category's place on the server, if it has one there.
  static func folder(of category: [String: JSONValue]) -> String? { category["place"]?["folder"]?.stringValue }

  /// KiB a second from bytes a second, as the apps' speed settings have them.
  static func kibibytes(_ bytes: Int64?) -> Int64 { (bytes ?? 0) / 1024 }

  /// Bytes a second from a speed setting in KiB a second, which can't overflow even for a setting that isn't a speed.
  static func bytes(kibibytes: Int?) -> Int { min(max(kibibytes ?? 0, 0), Int(EngineAccess.fastestLimit)) * 1024 }

  /// The body's length: 0 without one, nil for one that isn't a single number. "5, 6" from two headers would leave the rest
  /// of a body to be read as the next request.
  static func contentLength(_ head: HTTPRequestHead) -> Int? {
    guard let text = head.headers["content-length"] else { return 0 }
    guard (1...18).contains(text.utf8.count), text.utf8.allSatisfy({ $0 >= UInt8(ascii: "0") && $0 <= UInt8(ascii: "9") }) else { return nil }
    return Int(text)
  }
}
