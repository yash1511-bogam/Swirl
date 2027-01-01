import Foundation
import RemoteKit
import ServerCore
import Testing

@testable import Compatibility

/// An engine of the tests' own: it notes every call, answers what it was told to, and has the states it was given.
actor FakeEngine: CompatibilityEngine {
  nonisolated let folders: [String]
  private(set) var calls: [(method: String, arguments: JSONValue)] = []
  private var answers: [String: JSONValue] = [:]
  private var failures: [String: (code: String, message: String)] = [:]
  private var states: [String: JSONValue] = [:]

  init(folders: [String]) { self.folders = folders }

  func answer(_ method: String, _ value: JSONValue) { answers[method] = value }
  func fail(_ method: String, code: String, message: String) { failures[method] = (code, message) }
  func set(_ topic: String, _ value: JSONValue) { states[topic] = value }

  func call(_ method: String, _ arguments: JSONValue) async -> JSONValue {
    calls.append((method, arguments))
    if let failure = failures[method] { return ["error": ["message": .string(failure.message), "code": .string(failure.code)]] }
    return ["ok": answers[method] ?? .null]
  }

  func state(_ topic: String) async -> JSONValue? { states[topic] }

  nonisolated func space(at path: String) -> (free: Int64, total: Int64)? { (500_000_000_000, 1_000_000_000_000) }

  func methods() -> [String] { calls.map(\.method) }
  func last(_ method: String) -> JSONValue? { calls.last { $0.method == method }?.arguments }
}

enum Fixture {
  /// The interfaces' clock in the tests, which never moves, so that no wait ends by itself.
  static let time: Double = 1_700_001_000

  /// A hash that's quick to check: the least that the settings allow.
  static let password = "correct horse battery staple"
  static let hash: PasswordHash = try! Password.hash(password, logCost: 14)

  /// A folder that exists, since allowed folders are resolved on the disk.
  static let downloads: String = {
    let folder = FileManager.default.temporaryDirectory.appending(path: "swirl-compatibility-\(UUID().uuidString)/downloads")
    try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    return folder.resolvingSymlinksInPath().path
  }()

  static func interface(_ kind: CompatibilitySettings.Kind, rights: Set<CompatibilitySettings.Right> = [.add, .control]) -> CompatibilitySettings.Interface {
    CompatibilitySettings.Interface(
      kind: kind, addresses: [ServerSettings.Address(host: "0.0.0.0", port: kind.defaultPort, isIPv6: false)], user: "swirl", passwordHash: hash,
      person: 1, rights: rights, reach: .home, proxies: ["127.0.0.1"], hosts: ["nas.local"], origins: ["chrome-extension://abcdefghijklmnop"], line: 1)
  }

  static let v1 = "aaf4c61ddcc5e8a2dabede0f3b482cd9aea9434d"
  static let v2 = "cafebabecafebabecafebabecafebabecafebabecafebabecafebabecafebabe"

  /// Two transfers, as the bridge's `update` event has them.
  static let update: JSONValue = [
    "torrents": [
      [
        "id": .string(v1), "name": "Ubuntu 24.04", "activity": "downloading", "hasMetadata": true, "progress": 0.5, "wantedSize": 1000,
        "totalSize": 1000, "completedSize": 500, "downloadRate": 2048, "uploadRate": 0, "eta": 120, "connectedSeeds": 3, "connectedPeers": 2,
        "uploadedTotal": 10, "downloadedTotal": 500, "ratio": 0.02, "addedDate": 1_700_000_000, "savePath": .string(downloads), "isPrivate": false,
        "labels": ["linux"], "trackerHosts": ["tracker.example.org"], "isSequential": false, "isForceStarted": false, "queuePosition": 0,
        "availability": 1.5, "infoHashV1": .string(v1), "magnetURI": .string("magnet:?xt=urn:btih:\(v1)"), "priority": 2, "isComplete": false,
        "isStalled": false, "category": "c1",
      ],
      [
        "id": .string(v2), "name": "Big Buck Bunny", "activity": "seeding", "hasMetadata": true, "progress": 1, "wantedSize": 2000, "totalSize": 2000,
        "completedSize": 2000, "downloadRate": 0, "uploadRate": 100, "connectedSeeds": 0, "connectedPeers": 1, "uploadedTotal": 4000,
        "downloadedTotal": 2000, "ratio": 2, "addedDate": 1_690_000_000, "completedDate": 1_690_000_500, "savePath": .string(downloads),
        "isPrivate": true, "labels": [], "trackerHosts": [], "isSequential": false, "isForceStarted": false, "queuePosition": 1, "availability": 0,
        "infoHashV2": .string(v2), "magnetURI": "magnet:?xt=urn:btmh:1220cafe", "priority": 2, "isComplete": true, "isStalled": false,
        "ratioLimit": 2,
      ],
    ],
    "statistics": [
      "downloadRate": 2048, "uploadRate": 100, "sessionDownloaded": 500, "sessionUploaded": 100, "allTimeDownloaded": 9000, "allTimeUploaded": 7000,
      "dhtNodes": 120, "listenPort": 51413, "isListening": true, "alternativeSpeedsActive": false, "connectedPeers": 6,
      "blocklist": ["ipv4Ranges": 1000, "ipv6Ranges": 24],
    ],
    "labels": [["name": "linux", "count": 1]],
  ]

  static let settings: JSONValue = [
    "downloadLimitEnabled": true, "downloadLimit": 5000, "uploadLimitEnabled": false, "uploadLimit": 1000, "alternativeSpeedsEnabled": false,
    "alternativeDownloadLimit": 300, "alternativeUploadLimit": 50, "listenPort": 51413, "dhtEnabled": true, "pexEnabled": true, "lpdEnabled": false,
    "encryption": "prefer", "maxConnections": 200, "maxConnectionsPerTorrent": 50, "maxActiveDownloads": 3, "maxActiveSeeds": 3,
    "ratioLimitEnabled": false, "ratioLimit": 2, "scheduleEnabled": false, "scheduleStart": 540, "scheduleEnd": 1020, "scheduleDays": [2, 3, 4, 5, 6],
    "downloadFolderPath": .string(downloads), "peerTransport": "tcpAndUTP",
  ]

  static let categories: JSONValue = [
    "settings": ["version": 1, "categories": [["id": "c1", "name": "tv", "place": ["folder": .string(downloads + "/TV")]], ["id": "c2", "name": "movies"]]],
    "counts": ["c1": 1],
  ]

  static func engine() async -> FakeEngine {
    let engine = FakeEngine(folders: [downloads])
    await engine.set("update", update)
    await engine.set("settings", settings)
    await engine.set("categories", categories)
    return engine
  }

  /// A request's head exactly as a program sends it.
  static func head(_ text: String) -> HTTPRequestHead {
    let bytes = Array(text.replacing("\n", with: "\r\n").utf8)
    return try! HTTPRequestHead.parse(bytes)!.head
  }

  static func basic(_ user: String, _ password: String) -> String { "Basic " + Data("\(user):\(password)".utf8).base64EncodedString() }
}

extension HTTPResponse {
  var text: String { String(decoding: body, as: UTF8.self) }
  var json: JSONValue? { try? JSONValue(parsing: body) }
}
