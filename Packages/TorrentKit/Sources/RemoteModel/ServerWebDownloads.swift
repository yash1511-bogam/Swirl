import Foundation
import RemoteKit
import TorrentEngine

/// A server's web downloads as the bridge's `web` state has them (Android/Bridge/Sources/SwirlBridge/Engine+Web.swift), and
/// the answers of `web.inspect` and `web.pageLinks`. This module doesn't know DownloadKit's types, so they're read into plain
/// values, which the app turns into its own. Words in them are the server's, in its language. Every list is checked for its
/// length first, a download or link that can't be read is left out and counted, and a path on the server stays text: it never
/// becomes a file here.
extension RemoteStates {
  /// More than any server keeps. A longer list isn't read at all.
  public static let maximumWebDownloads = 100_000
  /// The links of one page: DownloadKit takes at most 5,000.
  public static let maximumPageLinks = 10_000
  /// The connections and places of one download: DownloadKit has at most 64 places.
  static let maximumLanes = 256
  /// Warnings, results and problems of one download.
  static let maximumNotes = 64
  /// An address, as the apps take them when they're typed.
  static let maximumAddress = 8_192
  /// Sizes beyond any real file's, as DownloadKit limits them too.
  static let largestFile: Int64 = 1 << 50
  /// About a terabyte a second, beyond any line's speed: a download's own limit above it is taken as this.
  static let largestSpeedLimit: Int64 = 1 << 40

  /// The `web` state: {downloads, waiting?, hasLoaded, pageOffer?}. The server's page offer is its own screen's, so it isn't read.
  public struct Web: Sendable, Hashable {
    /// In the queue's order.
    public var downloads: [WebDownload] = []
    /// What holds back every web download there now, in this device's words. Nil also for a kind this version doesn't know.
    public var waiting: WaitReason?
    public var hasLoaded = false
    public var unreadable = 0

    public init() {}
  }

  /// One web download on the server, as `JSON.webDownload` sends it.
  public struct WebDownload: Sendable, Hashable, Identifiable {
    /// One open connection, with the part of the file it loads.
    public struct Lane: Sendable, Hashable {
      public var host: String
      public var speed: Double
      public var position: Int64
      public var end: Int64?
      public var transport: String?
    }

    /// One place the file comes from: its own server, or a mirror.
    public struct Source: Sendable, Hashable {
      public var host: String
      /// `DownloadSourceStatus.State`'s name.
      public var state: String
      public var connections: Int
      public var speed: Double
      public var received: Int64
      public var errors: Int
      public var problem: String?
      public var etag: String?
      public var lastModified: Date?
    }

    public var id: String
    public var url: URL
    public var name: String
    /// `DownloadState`'s name: an unknown one is the app's to decide.
    public var state: String
    public var size: Int64?
    public var received: Int64
    public var speed: Double
    public var timeLeft: Double?
    public var lanes: [Lane]
    public var sources: [Source]
    /// How far its check is, 0 to 1, while it's checking.
    public var checked: Double?
    public var canContinue: Bool
    /// Where its file is on the server, while it isn't on its way to the cloud. Only ever shown.
    public var path: String?
    /// Where it goes instead of a folder, in the server's words.
    public var place: String?
    /// The server's cloud connection and the folder it goes to, or its file there once it arrived.
    public var cloudAccount: UUID?
    public var cloudPath: String?
    public var type: String?
    /// `DownloadCheck.Result`'s name, with what it means in the server's words.
    public var check: String
    public var checkMessage: String?
    public var checkLine: String?
    public var warnings: [String]
    public var error: String?
    /// It stopped because its server wants a name and password, or didn't take them.
    public var asksForSignIn: Bool
    /// Why nothing moves, in the server's words.
    public var reason: String?
    public var added: Date
    public var finished: Date?
    public var position: Int
    public var category: String?
    public var hasSignIn: Bool
    public var isHeld: Bool
    public var serviceFetches: Bool
    /// Bytes per second of its own, besides the limits for everything. Nil for none, and from a server that doesn't send it.
    public var speedLimit: Int?
    public var results: [String]
    public var problems: [String]
  }

  public static func web(_ value: JSONValue) throws -> Web {
    let m = try Members(value, at: "web")
    var result = Web()
    var seen = Set<String>()
    for item in try m.list("downloads", limit: maximumWebDownloads) ?? [] {
      guard let one = try? webDownload(item), seen.insert(one.id).inserted else {
        result.unreadable += 1
        continue
      }
      result.downloads.append(one)
    }
    // A reason that can't be read holds nothing back here: the server says it again with every change.
    if let waiting = (try? m.object("waiting")) ?? nil { result.waiting = try? RemoteDecoding.waitReason(waiting) }
    result.hasLoaded = try m.flag("hasLoaded") ?? false
    return result
  }

  static func webDownload(_ value: JSONValue) throws -> WebDownload {
    let m = try Members(value, at: "web.downloads")
    let id = try m.needText("id")
    guard isWebID(id) else { throw m.fail("id") }
    guard let url = address(try m.needText("url")) else { throw m.fail("url") }
    let state = try m.needText("state")
    guard state.utf8.count <= 32 else { throw m.fail("state") }
    let size = try m.int64("size").map { min(max($0, 0), largestFile) }
    let received = min(max(try m.int64("received") ?? 0, 0), size ?? largestFile)
    var lanes: [WebDownload.Lane] = []
    for item in try m.list("lanes", limit: maximumLanes) ?? [] {
      let lane = try Members(item, at: "web.downloads.lanes")
      lanes.append(
        WebDownload.Lane(
          host: line(try lane.text("host") ?? ""), speed: rate(try lane.double("speed")), position: min(max(try lane.int64("position") ?? 0, 0), largestFile),
          end: try lane.int64("end").map { min(max($0, 0), largestFile) }, transport: try lane.text("transport").map { line($0) }))
    }
    var sources: [WebDownload.Source] = []
    for item in try m.list("sources", limit: maximumLanes) ?? [] {
      let source = try Members(item, at: "web.downloads.sources")
      sources.append(
        WebDownload.Source(
          host: line(try source.text("host") ?? ""), state: line(try source.text("state") ?? ""), connections: max(try source.int("connections") ?? 0, 0),
          speed: rate(try source.double("speed")), received: max(try source.int64("received") ?? 0, 0), errors: max(try source.int("errors") ?? 0, 0),
          problem: try source.text("problem").map { clean($0) }, etag: try source.text("etag").map { line($0) }, lastModified: try source.date("lastModified")))
    }
    var cloudAccount: UUID?, cloudPath: String?
    if let cloud = try m.object("cloud") {
      cloudAccount = try uuid(cloud, "account")
      let path = try cloud.text("path") ?? ""
      guard path.utf8.count <= maximumText else { throw cloud.fail("path") }
      cloudPath = path
    }
    let path = try m.text("path")
    guard (path?.utf8.count ?? 0) <= maximumText else { throw m.fail("path") }
    let category = try m.text("category")
    guard (category?.utf8.count ?? 0) <= 256 else { throw m.fail("category") }
    // Nothing or less is no limit, as DownloadKit takes it.
    let speedLimit: Int? = try m.int64("speedLimit").flatMap { $0 > 0 ? Int(clamping: min($0, largestSpeedLimit)) : nil }
    return WebDownload(
      id: id, url: url, name: line(try m.text("name") ?? ""), state: state, size: size, received: received, speed: rate(try m.double("speed")),
      timeLeft: try m.double("timeLeft").flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }, lanes: lanes, sources: sources,
      checked: try m.double("checked").map(RemoteDecoding.fraction), canContinue: try m.flag("canContinue") ?? true, path: path.map { clean($0) },
      place: try m.text("place").map { line($0) }, cloudAccount: cloudAccount, cloudPath: cloudPath, type: try m.text("type").map { line($0) },
      check: line(try m.text("check") ?? "pending"), checkMessage: try m.text("checkMessage").map { clean($0) }, checkLine: try m.text("checkLine").map { line($0) },
      warnings: try notes(m, "warnings"), error: try m.text("error").map { clean($0) }, asksForSignIn: try m.flag("asksForSignIn") ?? false,
      reason: try m.text("reason").map { clean($0) }, added: try m.date("added") ?? Date(timeIntervalSince1970: 0), finished: try m.date("finished"),
      position: max(try m.int("position") ?? 0, 0), category: category, hasSignIn: try m.flag("hasSignIn") ?? false, isHeld: try m.flag("isHeld") ?? false,
      serviceFetches: try m.flag("serviceFetches") ?? false, speedLimit: speedLimit, results: try notes(m, "results"), problems: try notes(m, "problems"))
  }

  // MARK: Answers

  /// What `web.inspect` found out about a link on the server.
  public struct LinkAnswer: Sendable, Hashable {
    /// `LinkFacts.Kind`'s name, and the names of what it could be instead.
    public var kind: String
    public var alternatives: [String]
    /// Where it leads, after redirects.
    public var url: URL
    public var name: String?
    public var type: String?
    public var size: Int64?
    public var canContinue: Bool?
    public var isConfirmed: Bool
    /// Why its server couldn't be asked, in the server's words.
    public var problem: String?
  }

  public static func linkFacts(_ value: JSONValue) throws -> LinkAnswer {
    let m = try Members(value, at: "web.inspect")
    let kind = try m.needText("kind")
    guard kind.utf8.count <= 32 else { throw m.fail("kind") }
    guard let url = address(try m.needText("url")) else { throw m.fail("url") }
    let alternatives = try (m.texts("alternatives", limit: 16) ?? []).filter { $0.utf8.count <= 32 }
    return LinkAnswer(
      kind: kind, alternatives: alternatives, url: url, name: try m.text("name").map { line($0) }, type: try m.text("type").map { line($0) },
      size: try m.int64("size").map { min(max($0, 0), largestFile) }, canContinue: try m.flag("canContinue"), isConfirmed: try m.flag("isConfirmed") ?? false,
      problem: try m.text("problem").map { clean($0) })
  }

  /// A file that a page on the server's side links to.
  public struct PageLink: Sendable, Hashable {
    public var url: URL
    public var name: String
    public var text: String?
    /// `ContentKind`'s name.
    public var kind: String
  }

  /// `web.pageLinks`'s answer: {links, kinds}. The kinds follow from the links, so they're counted again where they're shown.
  public static func pageLinks(_ value: JSONValue) throws -> Decoded<PageLink> {
    let m = try Members(value, at: "web.pageLinks")
    var decoded = Decoded<PageLink>()
    var seen = Set<String>()
    for item in try m.list("links", limit: maximumPageLinks) ?? [] {
      guard let link = try? pageLink(item), seen.insert(link.url.absoluteString).inserted else {
        decoded.unreadable += 1
        continue
      }
      decoded.values.append(link)
    }
    return decoded
  }

  static func pageLink(_ value: JSONValue) throws -> PageLink {
    let m = try Members(value, at: "web.pageLinks.links")
    guard let url = address(try m.needText("url")) else { throw m.fail("url") }
    let kind = try m.needText("kind")
    guard kind.utf8.count <= 32 else { throw m.fail("kind") }
    return PageLink(url: url, name: line(try m.text("name") ?? ""), text: try m.text("text").map { line($0) }, kind: kind)
  }

  /// The ids of what `web.add`, `web.addMetalink` and `web.addPage` added, which can be many for a series.
  public static func addedIDs(_ value: JSONValue) -> [String] {
    guard case .array(let ids)? = value["ids"] else { return [] }
    return ids.prefix(maximumWebDownloads).compactMap { $0.stringValue.flatMap { isWebID($0) ? $0 : nil } }
  }

  // MARK: Parts

  /// DownloadKit names its downloads with UUIDs. Anything else that's short and plain is taken too, as a later version may.
  static func isWebID(_ id: String) -> Bool {
    !id.isEmpty && id.utf8.count <= 128 && id.unicodeScalars.allSatisfy { CharacterSet.alphanumerics.contains($0) && $0.isASCII || "-_.".unicodeScalars.contains($0) }
  }

  /// An address with a scheme, of a length that the apps take.
  static func address(_ text: String) -> URL? {
    guard !text.isEmpty, text.utf8.count <= maximumAddress, !text.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
      let url = URL(string: text), let scheme = url.scheme, !scheme.isEmpty
    else { return nil }
    return url
  }

  /// Words for one line: a name, a host, a kind.
  static func line(_ text: String) -> String { String(clean(text).filter { !$0.isNewline }.prefix(1_024)) }

  /// Bytes per second, never less than nothing and never what isn't a number.
  static func rate(_ value: Double?) -> Double {
    guard let value, value.isFinite, value > 0 else { return 0 }
    return value
  }

  static func notes(_ m: Members, _ key: String) throws -> [String] { try (m.texts(key, limit: maximumNotes) ?? []).map { clean($0) } }
}
