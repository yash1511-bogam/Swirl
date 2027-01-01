import Foundation
import RemoteKit

@testable import Compatibility
@testable import ServerCore

/// The entrances of the interfaces for programs made for Transmission and qBittorrent, for the attack tests. Server/ServerFuzz
/// links this file, and FuzzRegressionTests replays what once broke one of them, so both run the same code.
///
/// Each takes any bytes. What it can't read is refused, which is fine. What it reads has to hold together, and a thrown
/// `Violation` says where it doesn't: that's a finding, like a crash. The interfaces talk to an engine of this file's own, which
/// answers at once, so an exchange takes no time of the network's.
enum CompatibilityFuzz {
  typealias Parser = (name: String, maxLength: Int, seeds: @Sendable () -> [Data], run: @Sendable (Data) throws -> Void)
  /// `isolated` says that nothing but the input's own work runs meanwhile, so that its coverage means something.
  typealias Exchange = (name: String, maxLength: Int, isolated: Bool, seeds: @Sendable () -> [Data], run: @Sendable (Data) async throws -> Void)

  struct Violation: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
  }

  static let parsers: [Parser] = [("compatibility-form", 1 << 16, { formSeeds }, { try form($0) })]

  static let exchanges: [Exchange] = [
    ("transmission-rpc", 1 << 16, true, { transmissionSeeds }, { try await transmission($0) }),
    ("qbittorrent-api", 1 << 16, true, { qbittorrentSeeds }, { try await qbittorrent($0) }),
    ("compatibility-open", 1 << 13, true, { openSeeds }, { try await open($0) }),
  ]

  // MARK: Transmission's RPC

  /// A call of Transmission's RPC as a program sends it once it's signed in, to an interface whose rights the first byte
  /// chooses. Whatever the body says, the answer is an object with a result in words, arguments only as an object and a tag only
  /// when one was sent as a number, and JSON once written; and every call that reaches the engine is one the interface may make.
  static func transmission(_ input: Data) async throws {
    guard let first = input.first else { return }
    let rights = Self.rights(first)
    let engine = Engine(rights: rights)
    let service = TransmissionService(settings: interface(.transmission, rights: rights), engine: engine, ownNames: ["nas"], networks: { [] }, clock: { time })
    let answer = await service.rpc(Data(input.dropFirst()))
    if let problem = await engine.problem { throw Violation(problem) }
    guard case .object(let members) = answer, members["result"]?.stringValue != nil, members["arguments"].map({ $0.objectValue != nil }) ?? true else {
      throw Violation("the RPC answered \(String(decoding: answer.serialized.prefix(200), as: UTF8.self))")
    }
    if let tag = members["tag"], tag.intValue == nil { throw Violation("the tag \(tag) was sent back") }
    guard (try? JSONValue(parsing: answer.serialized)) != nil else { throw Violation("an answer isn't JSON once written") }
  }

  // MARK: qBittorrent's API

  /// A call of qBittorrent's API once a program signed in: its method by the second byte, its fields in the query and in a body
  /// that's a form, a form of several parts or neither, and rights by the first byte. Every call that reaches the engine is one
  /// the interface may make, the answer has a status and headers of one line each, and what's said to be JSON is.
  static func qbittorrent(_ input: Data) async throws {
    var bytes = FuzzBytes(input)
    let rights = Self.rights(bytes.byte())
    let name = methods[Int(bytes.byte()) % methods.count]
    let kind = bytes.byte() % 3
    let query = Form.decode(String(decoding: bytes.chunk(), as: UTF8.self))
    let body = bytes.rest()
    let type =
      switch kind {
      case 0: "application/x-www-form-urlencoded"
      case 1: "multipart/form-data; boundary=\(boundary)"
      default: "application/x-bittorrent"
      }
    let head = HTTPRequestHead(
      method: "POST", path: "/api/v2/" + name, query: query,
      headers: ["host": "nas.local:8080", "content-type": type, "content-length": String(body.count), "cookie": "SID=fuzz"])
    let engine = Engine(rights: rights)
    let service = QBittorrentService(settings: interface(.qbittorrent, rights: rights), engine: engine, ownNames: ["nas"], networks: { [] }, clock: { time })
    let response = await service.handle(
      HTTPRequest(head: head, body: body, peer: "192.168.1.20"), admission: Admission(client: "192.168.1.20", isEncrypted: false, session: "fuzz"))
    if let problem = await engine.problem { throw Violation(problem) }
    guard (100...599).contains(response.status) else { throw Violation("\(name) answered with the status \(response.status)") }
    for header in response.headers where header.name.isEmpty || header.name.contains(where: \.isNewline) {
      throw Violation("\(name) answered with a header named \(header.name)")
    }
    if response.header("Content-Type")?.hasPrefix("application/json") == true, (try? JSONValue(parsing: response.body)) == nil {
      throw Violation("\(name) answered with JSON that isn't")
    }
  }

  /// Every method of qBittorrent's API that Swirl has, and one it hasn't.
  static let methods = [
    "auth/login", "auth/logout", "app/version", "app/webapiVersion", "app/buildInfo", "app/defaultSavePath", "app/preferences", "app/setPreferences",
    "app/shutdown", "transfer/info", "transfer/speedLimitsMode", "transfer/toggleSpeedLimitsMode", "transfer/setSpeedLimitsMode", "transfer/downloadLimit",
    "transfer/uploadLimit", "transfer/setDownloadLimit", "transfer/setUploadLimit", "torrents/info", "torrents/count", "torrents/properties",
    "torrents/trackers", "torrents/webseeds", "torrents/files", "torrents/pieceStates", "torrents/pieceHashes", "torrents/add", "torrents/delete",
    "torrents/pause", "torrents/stop", "torrents/resume", "torrents/start", "torrents/recheck", "torrents/reannounce", "torrents/setForceStart",
    "torrents/setSuperSeeding", "torrents/toggleSequentialDownload", "torrents/toggleFirstLastPiecePrio", "torrents/setAutoManagement", "torrents/topPrio",
    "torrents/bottomPrio", "torrents/increasePrio", "torrents/decreasePrio", "torrents/setLocation", "torrents/rename", "torrents/renameFile",
    "torrents/renameFolder", "torrents/filePrio", "torrents/addTrackers", "torrents/removeTrackers", "torrents/editTracker", "torrents/setDownloadLimit",
    "torrents/setUploadLimit", "torrents/downloadLimit", "torrents/uploadLimit", "torrents/setShareLimits", "torrents/categories", "torrents/setCategory",
    "torrents/createCategory", "torrents/editCategory", "torrents/removeCategories", "torrents/tags", "torrents/addTags", "torrents/removeTags",
    "torrents/createTags", "torrents/deleteTags", "sync/maindata", "sync/torrentPeers", "log/main", "log/peers", "rss/items",
  ]

  // MARK: Before anything is read

  /// A request's head as both interfaces decide about it before anything else is read, from a peer the first byte picks: at
  /// home, outside, the trusted proxy, or over Tailscale. Nothing is read that the gate refuses, which answers 403 for outside
  /// and a name of its own for a Host that isn't the interface's; Transmission reads a body only with its session id, the right
  /// user and password and a length it takes; qBittorrent only to sign in or out until it handed out a session.
  static func open(_ input: Data) async throws {
    guard let first = input.first else { return }
    let peers = ["192.168.1.20", "203.0.113.9", "127.0.0.1", "2001:db8::9", "100.100.1.1", "fe80::1"]
    let peer = peers[Int(first) % peers.count]
    guard var head = (try? HTTPRequestHead.parse([UInt8](input.dropFirst())))?.head else { return }
    let rights: Set<CompatibilitySettings.Right> = [.add, .control]
    let engine = Engine(rights: rights)
    let transmission = TransmissionService(settings: interface(.transmission, rights: rights), engine: engine, ownNames: ["nas"], networks: { [] }, clock: { time })
    let qbittorrent = QBittorrentService(settings: interface(.qbittorrent, rights: rights), engine: engine, ownNames: ["nas"], networks: { [] }, clock: { time })
    // Each interface makes its session id when it starts: the input names it with a placeholder.
    if head.headers["x-transmission-session-id"] == "fuzz-session" { head.headers["x-transmission-session-id"] = transmission.sessionID }
    let decision = Gate(interface(.transmission, rights: rights), ownNames: ["nas"], networks: { [] }).decide(peer: peer, headers: head.headers)
    switch await transmission.open(head, peer: peer) {
    case .read(let limit, let admission):
      guard case .allowed(let client, _) = decision, admission.client == client else { throw Violation("Transmission's interface read from \(peer), which its gate refuses") }
      let path = head.path.hasSuffix("/") && head.path.count > 1 ? String(head.path.dropLast()) : head.path
      guard head.method == "POST", path == "/transmission/rpc" || path == "/rpc", head.headers["x-transmission-session-id"] == transmission.sessionID,
        head.headers["transfer-encoding"] == nil, (0...largestBody).contains(limit)
      else { throw Violation("Transmission's interface read \(limit) bytes of \(head.method) \(head.path)") }
      guard let authorization = head.headers["authorization"], authorization.lowercased().hasPrefix("basic "),
        let decoded = Data(base64Encoded: String(authorization.dropFirst(6)).trimmingCharacters(in: .whitespaces)),
        String(data: decoded, encoding: .utf8) == "swirl:" + password
      else { throw Violation("Transmission's interface read a request without the right user and password") }
    case .answer(let response):
      try checkRefusal(response, decision: decision, wrongHost: 421)
    }
    switch await qbittorrent.open(head, peer: peer) {
    case .read(let limit, let admission):
      guard case .allowed(let client, let isEncrypted) = decision, admission.client == client, admission.isEncrypted == isEncrypted else {
        throw Violation("qBittorrent's interface read from \(peer), which its gate refuses")
      }
      let name = head.path.hasPrefix("/api/v2/") ? String(head.path.dropFirst("/api/v2/".count)) : ""
      guard name == "auth/login" || name == "auth/logout", head.method == "POST", (0...(8 << 10)).contains(limit) else {
        throw Violation("qBittorrent's interface read \(limit) bytes of \(head.method) \(head.path) without a session it handed out")
      }
    case .answer(let response):
      try checkRefusal(response, decision: decision, wrongHost: 400)
    }
  }

  private static func checkRefusal(_ response: HTTPResponse, decision: Gate.Decision, wrongHost: Int) throws {
    switch decision {
    case .outside, .unnamedProxy: guard response.status == 403 else { throw Violation("a request from outside was answered with \(response.status)") }
    case .wrongHost: guard response.status == wrongHost else { throw Violation("a request for another host was answered with \(response.status)") }
    case .allowed: break
    }
  }

  // MARK: Forms

  /// What programs send as fields and files: the content type, the cookies and the body come from the input. Every limit holds:
  /// 256 fields, 64 parts, names of at most 1,024 characters, a boundary of 1 to 70 and 32 cookies; no part's data holds the
  /// boundary that ends it; and a form that Swirl makes for programs reads back as what it was made of.
  static func form(_ input: Data) throws {
    var bytes = FuzzBytes(input)
    let type = String(decoding: bytes.chunk(), as: UTF8.self), cookie = String(decoding: bytes.chunk(), as: UTF8.self)
    let value = String(decoding: bytes.chunk().filter { $0 != 0x0D }, as: UTF8.self), file = bytes.chunk()
    let body = bytes.rest()
    let fields = Form.decode(body)
    guard fields.count <= 256, fields.keys.allSatisfy({ !$0.isEmpty }) else { throw Violation("a form of \(fields.count) fields was read") }
    if let named = Multipart.boundary(of: type) {
      guard (1...70).contains(named.utf8.count) else { throw Violation("the boundary \(named) was taken") }
      if let parts = Multipart.parse(body, type: type) {
        guard parts.count <= 64 else { throw Violation("a form of \(parts.count) parts was read") }
        let delimiter = Data(("\r\n--" + named).utf8)
        for part in parts {
          guard part.name.count <= 1_024, (part.filename?.count ?? 0) <= 1_024 else { throw Violation("a part named \(part.name.prefix(40)) was read") }
          guard part.data.count <= body.count, part.data.range(of: delimiter) == nil else { throw Violation("a part's data holds the boundary that ends it") }
        }
      }
    } else if Multipart.parse(body, type: type) != nil {
      throw Violation("a form was read without a boundary")
    }
    let request = HTTPRequest(
      head: HTTPRequestHead(method: "POST", path: "/api/v2/torrents/add", query: [:], headers: ["cookie": cookie, "content-type": type]), body: body,
      peer: "192.168.1.20")
    guard request.cookies.count <= 32 else { throw Violation("\(request.cookies.count) cookies were read") }
    _ = (request.fields, request.files)
    // Fields without a CR, and files without the boundary, as Swirl's own programs send them.
    guard file.range(of: Data("\r\n--\(boundary)".utf8)) == nil else { return }
    let made = Multipart.make(boundary: boundary, fields: [("a", value)], files: [(name: "torrents", filename: "x.torrent", data: file)])
    guard let parts = Multipart.parse(made, type: "multipart/form-data; boundary=\(boundary)"), parts.count == 2,
      parts[0] == Multipart.Part(name: "a", filename: nil, data: Data(value.utf8)), parts[1] == Multipart.Part(name: "torrents", filename: "x.torrent", data: file)
    else { throw Violation("a form Swirl makes doesn't read back as it was made") }
  }

  // MARK: The engine

  /// An engine that answers as the bridge does, at once, and notes the first call that breaks what the interfaces promise: only
  /// methods they use, nothing their rights don't allow, folders inside the allowed ones, no torrent file named by its path on
  /// the server, and among the settings only speed limits, within what the engine counts.
  actor Engine: CompatibilityEngine {
    nonisolated let folders = [CompatibilityFuzz.downloads]
    let rights: Set<CompatibilitySettings.Right>
    private(set) var problem: String?

    init(rights: Set<CompatibilitySettings.Right>) { self.rights = rights }

    func call(_ method: String, _ arguments: JSONValue) async -> JSONValue {
      if problem == nil { problem = Self.check(method, arguments, rights: rights, folders: folders) }
      switch method {
      case "torrent.details": return ["ok": CompatibilityFuzz.details]
      case "settings.get": return ["ok": CompatibilityFuzz.settings]
      case "category.list": return ["ok": CompatibilityFuzz.categories["settings"] ?? .null]
      case "torrent.add", "torrent.addMagnet", "torrent.inspect": return ["ok": ["id": .string(CompatibilityFuzz.v1), "name": "Ubuntu 24.04"]]
      case "torrent.remove" where arguments["ids"]?.arrayValue?.isEmpty != false:
        return ["error": ["message": "Nothing to remove.", "code": "missing"]]
      default: return ["ok": .null]
      }
    }

    func state(_ topic: String) async -> JSONValue? {
      switch topic {
      case "update": CompatibilityFuzz.update
      case "settings": CompatibilityFuzz.settings
      case "categories": CompatibilityFuzz.categories
      default: nil
      }
    }

    nonisolated func space(at path: String) -> (free: Int64, total: Int64)? { (500_000_000_000, 1_000_000_000_000) }

    /// What's wrong with a call, or nil.
    static func check(_ method: String, _ arguments: JSONValue, rights: Set<CompatibilitySettings.Right>, folders: [String]) -> String? {
      guard let rule = EngineAccess.methods[method] else { return "the interface called \(method), which it never may" }
      let given = arguments.objectValue ?? [:]
      var need = rule.need
      // As the bridge reads a flag (`Arguments.flag`): any number but zero counts, also in a string.
      func isSet(_ value: JSONValue?) -> Bool {
        switch value {
        case .bool(let flag)?: flag
        case .integer(let number)?: number != 0
        case .double(let number)?: number != 0
        case .string(let text)?: (Double(text) ?? 0) != 0
        default: false
        }
      }
      if method == "torrent.remove", isSet(given["deleteData"]) || isSet(given["deleteFiles"]) { need = .delete }
      let isAllowed =
        switch need {
        case .look: true
        case .add: rights.contains(.add)
        case .control: rights.contains(.control)
        case .delete: rights.contains(.delete)
        }
      guard isAllowed else { return "\(method) reached the engine without the right to it" }
      if method == "torrent.inspect", given["path"] != nil { return "a torrent file was named by its path on the server" }
      if method == "settings.set" {
        for (key, value) in given {
          guard EngineAccess.speedSettings.contains(key) else { return "the setting \(key) was changed" }
          if case .integer(let number) = value, !(0...EngineAccess.fastestLimit).contains(number) { return "\(key) was set to \(number)" }
          if case .double(let number) = value { return "\(key) was set to \(number), which isn't a whole number" }
        }
      }
      // Inside the allowed folders as remote control's rule resolves them, which is how the interfaces check them too.
      let roots = FolderRule(folders).roots
      for path in rule.paths {
        for folder in strings(at: path[...], in: arguments) where !roots.contains(where: { $0 == "/" || folder == $0 || folder.hasPrefix($0 + "/") }) {
          return "\(method) named the folder \(folder)"
        }
      }
      return nil
    }

    /// The strings at a path of members, where there are any.
    static func strings(at path: ArraySlice<String>, in value: JSONValue) -> [String] {
      guard let first = path.first else { return value.stringValue.map { [$0] } ?? [] }
      return value[first].map { strings(at: path.dropFirst(), in: $0) } ?? []
    }
  }

  // MARK: What the engine knows

  /// The interfaces' clock, which never moves, so that no wait ends by itself.
  static let time: Double = 1_700_001_000
  static let password = "swirl-fuzz"
  /// Hashed with so little work that every try takes a moment: what's tried here is what comes before and after the check.
  static let hash: PasswordHash = {
    let salt = Data(repeating: 7, count: 16)
    let derived = (try? Password.scrypt(password: Array(password.utf8), salt: Array(salt), cost: 2, blockSize: 1, parallelism: 1, length: 32)) ?? []
    return PasswordHash(logCost: 1, blockSize: 1, parallelism: 1, salt: salt, hash: Data(derived))
  }()
  static let boundary = "swirl-fuzz-boundary"

  /// The only folder programs may name, which exists, since allowed folders are resolved on the disk.
  static let downloads: String = {
    let folder = FileManager.default.temporaryDirectory.appending(path: "swirl-fuzz-compatibility-\(ProcessInfo.processInfo.processIdentifier)/downloads")
    try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    return folder.resolvingSymlinksInPath().path
  }()

  static func interface(_ kind: CompatibilitySettings.Kind, rights: Set<CompatibilitySettings.Right>) -> CompatibilitySettings.Interface {
    CompatibilitySettings.Interface(
      kind: kind, addresses: [ServerSettings.Address(host: "0.0.0.0", port: kind.defaultPort, isIPv6: false)], user: "swirl", passwordHash: hash,
      person: 1, rights: rights, reach: .home, proxies: ["127.0.0.1"], hosts: ["nas.local"], origins: ["chrome-extension://abcdefghijklmnop"], line: 1)
  }

  static func rights(_ byte: UInt8) -> Set<CompatibilitySettings.Right> { [[], [.add], [.control], [.add, .control], [.add, .control, .delete]][Int(byte) % 5] }

  static let v1 = "aaf4c61ddcc5e8a2dabede0f3b482cd9aea9434d"
  static let v2 = "cafebabecafebabecafebabecafebabecafebabecafebabecafebabecafebabe"

  /// Two transfers, as the bridge's `update` event has them.
  static var update: JSONValue {
    [
      "torrents": [
        [
          "id": .string(v1), "name": "Ubuntu 24.04", "activity": "downloading", "hasMetadata": true, "progress": 0.5, "wantedSize": 1000, "totalSize": 1000,
          "completedSize": 500, "downloadRate": 2048, "uploadRate": 0, "eta": 120, "connectedSeeds": 3, "connectedPeers": 2, "uploadedTotal": 10,
          "downloadedTotal": 500, "ratio": 0.02, "addedDate": 1_700_000_000, "savePath": .string(downloads), "isPrivate": false, "labels": ["linux"],
          "trackerHosts": ["tracker.example.org"], "queuePosition": 0, "availability": 1.5, "infoHashV1": .string(v1), "priority": 2, "category": "c1",
          "magnetURI": .string("magnet:?xt=urn:btih:\(v1)"),
        ],
        [
          "id": .string(v2), "name": "Big Buck Bunny", "activity": "seeding", "hasMetadata": true, "progress": 1, "wantedSize": 2000, "totalSize": 2000,
          "completedSize": 2000, "downloadRate": 0, "uploadRate": 100, "queuePosition": 1, "savePath": .string(downloads + "/Films"), "isPrivate": true,
          "infoHashV2": .string(v2), "isComplete": true, "ratioLimit": 2, "addedDate": 1_690_000_000, "completedDate": 1_690_000_500,
        ],
      ],
      "statistics": [
        "downloadRate": 2048, "uploadRate": 100, "sessionDownloaded": 500, "sessionUploaded": 100, "dhtNodes": 120, "listenPort": 51413,
        "isListening": true, "alternativeSpeedsActive": false, "connectedPeers": 6, "blocklist": ["ipv4Ranges": 1000, "ipv6Ranges": 24],
      ],
      "labels": [["name": "linux", "count": 1]],
    ]
  }

  static var settings: JSONValue {
    [
      "downloadLimitEnabled": true, "downloadLimit": 5000, "uploadLimitEnabled": false, "uploadLimit": 1000, "alternativeSpeedsEnabled": false,
      "alternativeDownloadLimit": 300, "alternativeUploadLimit": 50, "listenPort": 51413, "dhtEnabled": true, "pexEnabled": true, "encryption": "prefer",
      "maxActiveDownloads": 3, "ratioLimitEnabled": false, "ratioLimit": 2, "downloadFolderPath": .string(downloads),
    ]
  }

  static var categories: JSONValue {
    [
      "settings": ["version": 1, "categories": [["id": "c1", "name": "tv", "place": ["folder": .string(downloads + "/TV")]], ["id": "c2", "name": "movies"]]],
      "counts": ["c1": 1],
    ]
  }

  /// A transfer's details: its files, peers, trackers and pieces.
  static var details: JSONValue {
    [
      "files": [["index": 0, "path": ["ubuntu.iso"], "length": 1000, "progress": 0.5, "priority": 4], ["index": 1, "path": ["notes", "a.txt"], "length": 10]],
      "peers": [["address": "203.0.113.5:6881", "client": "qBittorrent 4.6", "progress": 0.25, "downloadRate": 100, "isEncrypted": true]],
      "trackers": [["url": "udp://tracker.example.org:1337/announce", "status": "working", "seeds": 5, "peers": 7, "tier": 0]],
      "pieces": ["pieceCount": 4, "pieceLength": 256, "verified": 2, "have": "wA==", "availability": [1, 2, 0, 3]],
      "comment": "Fuzz", "createdBy": "Swirl", "pieceLength": 256, "webSeeds": [],
    ]
  }

  // MARK: Seeds

  static var transmissionSeeds: [Data] {
    let calls = [
      #"{"method":"torrent-get","arguments":{"fields":["id","name","status","files","fileStats","peers","trackerStats","pieces","hashString"],"ids":[1,"aaf4c61ddcc5e8a2dabede0f3b482cd9aea9434d"]},"tag":7}"#,
      #"{"method":"torrent-get","arguments":{"fields":["id","name"],"ids":"recently-active","format":"table"},"tag":"x"}"#,
      #"{"method":"torrent-add","arguments":{"filename":"magnet:?xt=urn:btih:c12fe1c06bba254a9dc9f519b335aa7c1367a88a","download-dir":"/etc","paused":true}}"#,
      #"{"method":"torrent-add","arguments":{"metainfo":"ZDQ6aW5mb2Q2Omxlbmd0aGkxZTQ6bmFtZTE6YTEyOnBpZWNlIGxlbmd0aGkxNjM4NGU2OnBpZWNlczIwOmFhYWFhYWFhYWFhYWFhYWFhYWFhZWU=","labels":["a"]}}"#,
      #"{"method":"torrent-set","arguments":{"ids":[2],"downloadLimit":100,"downloadLimited":true,"seedRatioLimit":1.5,"files-unwanted":[0],"labels":["x"],"location":"/tmp"}}"#,
      #"{"method":"torrent-set-location","arguments":{"ids":[1],"location":"/var/../etc","move":true}}"#,
      #"{"method":"torrent-remove","arguments":{"ids":[1,2],"delete-local-data":true}}"#,
      #"{"method":"session-set","arguments":{"speed-limit-down":1e30,"speed-limit-down-enabled":true,"download-dir":"/","peer-port":1}}"#,
      #"{"method":"free-space","arguments":{"path":"/"}}"#, #"{"method":"queue-move-top","arguments":{"ids":[2]}}"#,
      #"{"method":"torrent-rename-path","arguments":{"ids":[1],"path":"ubuntu.iso","name":"../x"}}"#, #"{"method":"session-get"}"#,
      #"{"method":"session-stats"}"#, #"{"method":"port-test"}"#, #"{"method":"blocklist-update"}"#, #"{"method":"session-close"}"#,
      #"{"method":"nothing","arguments":[]}"#, "not json", "[" + String(repeating: "[", count: 40) + "]",
    ]
    return calls.enumerated().map { Data([UInt8($0.offset % 5)]) + Data($0.element.utf8) }
  }

  static var qbittorrentSeeds: [Data] {
    func index(_ name: String) -> UInt8 { UInt8(methods.firstIndex(of: name) ?? 0) }
    let torrent = Data("d4:infod6:lengthi1e4:name1:a12:piece lengthi16384e6:pieces20:aaaaaaaaaaaaaaaaaaaaee".utf8)
    let form = Multipart.make(
      boundary: boundary, fields: [("savepath", "/etc"), ("category", "tv"), ("tags", "a,b"), ("paused", "true")],
      files: [(name: "torrents", filename: "a.torrent", data: torrent)])
    let calls: [(UInt8, String, UInt8, String, Data)] = [
      (4, "torrents/add", 1, "", form), (3, "torrents/add", 0, "", Data("urls=magnet:?xt=urn:btih:c12fe1c06bba254a9dc9f519b335aa7c1367a88a&savepath=/tmp".utf8)),
      (4, "torrents/delete", 0, "hashes=all&deleteFiles=true", Data()), (2, "torrents/setLocation", 0, "", Data("hashes=\(v1)&location=/etc".utf8)),
      (3, "app/setPreferences", 0, "", Data(#"json={"dl_limit":1000,"save_path":"/","listen_port":1}"#.utf8)),
      (0, "torrents/info", 0, "filter=downloading&category=tv&sort=name&reverse=true&limit=1&offset=-5", Data()),
      (1, "torrents/files", 0, "hash=\(v1)&indexes=0|1|99", Data()), (3, "torrents/filePrio", 0, "", Data("hash=\(v1)&id=0|1&priority=7".utf8)),
      (3, "sync/maindata", 0, "rid=0", Data()), (3, "torrents/createCategory", 0, "", Data("category=films&savePath=/root".utf8)),
      (3, "torrents/addTrackers", 0, "", Data("hash=\(v1)&urls=udp://a.example:1%0Ahttp://b.example/announce".utf8)),
      (3, "auth/login", 0, "", Data("username=swirl&password=swirl-fuzz".utf8)), (3, "rss/items", 2, "", Data([0, 1, 2])),
    ]
    return calls.map { rights, name, kind, query, body in Data([rights, index(name), kind]) + FuzzBytes.chunk(Data(query.utf8)) + body }
  }

  static var openSeeds: [Data] {
    let right = "Basic " + Data("swirl:\(password)".utf8).base64EncodedString(), wrong = "Basic " + Data("swirl:guess".utf8).base64EncodedString()
    let heads: [(UInt8, String)] = [
      (0, "POST /transmission/rpc HTTP/1.1\r\nHost: nas.local:9091\r\nAuthorization: \(right)\r\nX-Transmission-Session-Id: fuzz-session\r\nContent-Length: 40\r\n\r\n"),
      (0, "POST /transmission/rpc/ HTTP/1.1\r\nHost: 192.168.1.2:9091\r\nAuthorization: \(right)\r\nContent-Length: 2\r\n\r\n"),
      (0, "POST /rpc HTTP/1.1\r\nHost: nas.local\r\nAuthorization: \(wrong)\r\nX-Transmission-Session-Id: fuzz-session\r\n\r\n"),
      (1, "POST /transmission/rpc HTTP/1.1\r\nHost: nas.local\r\nAuthorization: \(right)\r\nX-Transmission-Session-Id: fuzz-session\r\n\r\n"),
      (2, "POST /api/v2/auth/login HTTP/1.1\r\nHost: nas.local:8080\r\nX-Forwarded-For: 203.0.113.9\r\nX-Forwarded-Proto: https\r\nContent-Length: 30\r\n\r\n"),
      (2, "GET /api/v2/app/version HTTP/1.1\r\nHost: nas.local\r\nForwarded: for=\"[2001:db8::7]:4711\";proto=https, for=127.0.0.1\r\n\r\n"),
      (0, "GET /api/v2/torrents/info HTTP/1.1\r\nHost: nas.local:8080\r\nCookie: SID=abc; other=1\r\nOrigin: https://evil.example\r\n\r\n"),
      (0, "POST /api/v2/auth/login HTTP/1.1\r\nHost: evil.example\r\nContent-Length: 99999\r\n\r\n"),
      (4, "POST /api/v2/auth/logout HTTP/1.1\r\nHost: nas.local\r\nTransfer-Encoding: chunked\r\n\r\n"),
      (5, "POST /transmission/rpc HTTP/1.1\r\nHost: [fe80::2]:9091\r\nAuthorization: \(right)\r\nX-Transmission-Session-Id: fuzz-session\r\nContent-Length: 99999999\r\n\r\n"),
    ]
    return heads.map { Data([$0.0]) + Data($0.1.utf8) }
  }

  static var formSeeds: [Data] {
    let made = Multipart.make(
      boundary: "b", fields: [("a", "1"), ("b", "two\r\nlines")], files: [(name: "torrents", filename: "x\".torrent", data: Data([0x2D, 0x2D, 0x62]))])
    let parts: [(String, String, String, Data, Data)] = [
      ("multipart/form-data; boundary=b", "SID=1; a=2; =3; b", "value", Data([1, 2]), made),
      ("multipart/form-data; boundary=\"" + String(repeating: "x", count: 71) + "\"", "", "", Data(), Data("--x\r\n".utf8)),
      ("application/x-www-form-urlencoded", String(repeating: "c=1;", count: 40), "v\r\n--swirl-fuzz-boundary", Data("\r\n--swirl-fuzz-boundary".utf8),
        Data("a=1&&=x&b=%ZZ&c&d=%E2%9C%93+x".utf8)),
      ("multipart/form-data; boundary=b", "", "", Data(), Data("--b\r\nContent-Disposition: form-data; name=\"a\"\r\n\r\nno end".utf8)),
    ]
    return parts.map { FuzzBytes.chunk(Data($0.0.utf8)) + FuzzBytes.chunk(Data($0.1.utf8)) + FuzzBytes.chunk(Data($0.2.utf8)) + FuzzBytes.chunk($0.3) + $0.4 }
  }
}
