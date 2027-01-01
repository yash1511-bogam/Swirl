import Foundation
import RemoteKit
import ServerCore

/// qBittorrent's WebUI API v2 (its "WebUI API (qBittorrent 4.1+)" description), as qBittorrent 4.6 with WebAPI 2.9.3 has it,
/// for the programs made for qBittorrent: `POST /api/v2/auth/login` gives a session in the `SID` cookie, and every request
/// whose `Origin` or `Referer` names another site is refused, as qBittorrent's protection against cross-site requests does.
/// qBittorrent 5's names for pausing and resuming (`stop`, `start`) work too. Categories are Swirl's categories, by name,
/// and tags are Swirl's labels. What Swirl has no equivalent for is answered empty or neutral, as Docs/SERVER.md lists.
public actor QBittorrentService: CompatibilityInterface {
  public nonisolated let kind = CompatibilitySettings.Kind.qbittorrent
  static let version = "v4.6.7"
  static let apiVersion = "2.9.3"
  /// Sessions without a request for this long are over, as qBittorrent's are.
  static let sessionTime: Double = 3600
  static let maximumSessions = 64

  let settings: CompatibilitySettings.Interface
  let gate: Gate
  let access: EngineAccess
  private var waits = Waits()
  private var rate = RequestRate()
  private var sessions: [String: Session] = [:]
  private var lastActive: [String: Double] = [:]
  private var goals: [String: (ratio: Double?, minutes: Int?)] = [:]

  /// What one session was sent last by `sync/maindata`, so that the next answer only has what changed.
  struct Session: Sendable {
    var lastUse: Double
    var rid = 0
    var sent: Snapshot?
  }

  struct Snapshot: Sendable {
    var torrents: [String: [String: JSONValue]]
    var categories: [String: JSONValue]
    var tags: Set<String>
    var server: [String: JSONValue]
  }

  /// The seconds since 1970.
  let clock: @Sendable () -> Double

  public init(
    settings: CompatibilitySettings.Interface, engine: any CompatibilityEngine, ownNames: [String], networks: @escaping @Sendable () -> [Gate.Network],
    clock: @escaping @Sendable () -> Double = wallClock
  ) {
    self.clock = clock
    self.settings = settings
    gate = Gate(settings, ownNames: ownNames, networks: networks)
    access = EngineAccess(engine: engine, rights: settings.rights)
  }

  // MARK: HTTP

  /// The methods that only read, which may come as GET. Everything else has to be a POST, as qBittorrent 4.4 and later have it.
  static let reading: Set<String> = [
    "app/version", "app/webapiVersion", "app/buildInfo", "app/preferences", "app/defaultSavePath", "transfer/info", "transfer/speedLimitsMode",
    "transfer/downloadLimit", "transfer/uploadLimit", "torrents/info", "torrents/properties", "torrents/trackers", "torrents/webseeds",
    "torrents/files", "torrents/pieceStates", "torrents/pieceHashes", "torrents/categories", "torrents/tags", "torrents/downloadLimit",
    "torrents/uploadLimit", "torrents/count", "sync/maindata", "sync/torrentPeers", "log/main", "log/peers",
  ]

  public func open(_ head: HTTPRequestHead, peer: String) async -> Opening {
    let client: String
    let isEncrypted: Bool
    switch gate.decide(peer: peer, headers: head.headers) {
    case .allowed(let who, let encrypted):
      client = who
      isEncrypted = encrypted
    case .outside, .unnamedProxy: return .answer(.text(403, "Forbidden: Swirl only answers the home network, or an encrypted address in front of it."))
    case .wrongHost: return .answer(.text(400, "Unacceptable Host header: add the name to hosts in [compatibility.qbittorrent]."))
    }
    let now = clock()
    guard rate.take(client, now: now) else { return .answer(TransmissionService.retry(429, after: 5, "Too many requests.")) }
    guard isSameSite(head.headers) else { return .answer(.text(401, "Unauthorized")) }
    guard head.path.hasPrefix("/api/v2/") else {
      return .answer(.text(404, "Swirl has no qBittorrent web interface. Use Swirl’s apps, or a program made for qBittorrent."))
    }
    let name = String(head.path.dropFirst("/api/v2/".count))
    if head.headers["transfer-encoding"] != nil { return .answer(.text(411, "Send the request with a Content-Length.")) }
    guard let length = Common.contentLength(head) else { return .answer(.text(400, "Bad Request")) }
    if name == "auth/login" || name == "auth/logout" {
      guard head.method == "POST" else { return .answer(.text(405, "Method Not Allowed")) }
      if name == "auth/login", let wait = waits.waiting(client, now: now) {
        return .answer(TransmissionService.retry(403, after: wait, "Your IP address has been banned after too many failed authentication attempts."))
      }
      guard length <= 8 << 10 else { return .answer(.text(413, "Payload Too Large")) }
      return .read(limit: length, admission: Admission(client: client, isEncrypted: isEncrypted, session: session(head)))
    }
    guard let id = session(head) else { return .answer(.text(403, "Forbidden")) }
    sessions[id]?.lastUse = now
    guard head.method == "POST" || (Self.reading.contains(name) && (head.method == "GET" || head.method == "HEAD")) else {
      return .answer(.text(405, "Method Not Allowed"))
    }
    guard length <= (name == "torrents/add" ? largestBody : 1 << 20) else { return .answer(.text(413, "Payload Too Large")) }
    return .read(limit: length, admission: Admission(client: client, isEncrypted: isEncrypted, session: id))
  }

  /// qBittorrent's protection against cross-site requests: a request whose `Origin`, or else `Referer`, names another site than
  /// the one it was sent to is refused. Origins that the owner listed, such as a browser extension's, may.
  func isSameSite(_ headers: [String: String]) -> Bool {
    guard let host = headers["host"]?.lowercased() else { return false }
    if let origin = headers["origin"]?.lowercased(), origin != "null" {
      if settings.origins.contains(origin) { return true }
      return Self.authority(of: origin) == host
    }
    if let referer = headers["referer"]?.lowercased() { return Self.authority(of: referer) == host }
    return true
  }

  /// "https://nas.local:8080/x" as "nas.local:8080".
  static func authority(of address: String) -> String? {
    guard let scheme = address.range(of: "://") else { return nil }
    let rest = address[scheme.upperBound...]
    let end = rest.firstIndex { $0 == "/" || $0 == "?" || $0 == "#" } ?? rest.endIndex
    let authority = rest[..<end]
    return String(authority[(authority.lastIndex(of: "@").map { authority.index(after: $0) } ?? authority.startIndex)...])
  }

  /// The session that the request's SID names, if it's still one.
  private func session(_ head: HTTPRequestHead) -> String? {
    let cookies = HTTPRequest(head: head, peer: "").cookies
    guard let id = cookies["SID"], let session = sessions[id] else { return nil }
    guard clock() - session.lastUse < Self.sessionTime else {
      sessions[id] = nil
      return nil
    }
    return id
  }

  public func handle(_ request: HTTPRequest, admission: Admission) async -> HTTPResponse {
    let name = String(request.path.dropFirst("/api/v2/".count))
    if name == "auth/login" { return await login(request, admission) }
    if name == "auth/logout" {
      if let id = admission.session { sessions[id] = nil }
      var response = HTTPResponse.text(200, "")
      response.add("Set-Cookie", "SID=; HttpOnly; SameSite=Strict; Path=/; Max-Age=0")
      return response
    }
    do throws(Refusal) {
      return try await route(name, request.fields, request, session: admission.session ?? "")
    } catch {
      switch error.kind {
      case .forbidden, .forbiddenFolder: return .text(403, error.message)
      case .notFound: return .text(404, "Torrent hash was not found")
      case .invalid: return .text(400, error.message)
      case .duplicate, .failed: return .text(409, error.message)
      }
    }
  }

  private func login(_ request: HTTPRequest, _ admission: Admission) async -> HTTPResponse {
    let fields = request.fields
    let now = clock()
    if let wait = waits.waiting(admission.client, now: now) {
      return TransmissionService.retry(403, after: wait, "Your IP address has been banned after too many failed authentication attempts.")
    }
    let user = fields["username"] ?? "", password = fields["password"] ?? ""
    guard let isRight = await Password.check(password, against: settings.passwordHash) else {
      return TransmissionService.retry(503, after: 1, "Busy: try again in a moment.")
    }
    guard isRight, Password.equal(Array(user.utf8), Array(settings.user.utf8)) else {
      waits.failed(admission.client, now: clock())
      return .text(200, "Fails.")
    }
    waits.succeeded(admission.client)
    let expired = sessions.filter { now - $0.value.lastUse >= Self.sessionTime }.map(\.key)
    for id in expired { sessions[id] = nil }
    if sessions.count >= Self.maximumSessions, let oldest = sessions.min(by: { $0.value.lastUse < $1.value.lastUse })?.key { sessions[oldest] = nil }
    let id = Password.token(32)
    sessions[id] = Session(lastUse: now)
    var response = HTTPResponse.text(200, "Ok.")
    response.add("Set-Cookie", "SID=\(id); HttpOnly; SameSite=Strict; Path=/" + (admission.isEncrypted ? "; Secure" : ""))
    return response
  }

  // MARK: Methods

  // swiftlint:disable:next cyclomatic_complexity function_body_length
  func route(_ name: String, _ f: [String: String], _ request: HTTPRequest, session: String) async throws(Refusal) -> HTTPResponse {
    switch name {
    case "app/version": return .text(200, Self.version)
    case "app/webapiVersion": return .text(200, Self.apiVersion)
    case "app/buildInfo":
      return .json(["qt": "", "libtorrent": "", "boost": "", "openssl": "", "zlib": "", "bitness": .whole(MemoryLayout<Int>.size * 8)])
    case "app/defaultSavePath": return .text(200, (await Common.settings(access))["downloadFolderPath"]?.stringValue ?? access.engine.folders.first ?? "")
    case "app/preferences": return .json(.object(preferences(await Common.settings(access))))
    case "app/setPreferences": try await setPreferences(f["json"] ?? "")
    case "app/shutdown": throw Refusal(.forbidden, "Swirl Server keeps running: stop it on the server itself.")

    case "transfer/info": return .json(.object(await transferInfo()))
    case "transfer/speedLimitsMode": return .text(200, await isAlternative() ? "1" : "0")
    case "transfer/toggleSpeedLimitsMode": try await access.call("settings.set", ["alternativeSpeedsEnabled": .bool(!(await isAlternative()))])
    case "transfer/setSpeedLimitsMode": try await access.call("settings.set", ["alternativeSpeedsEnabled": .bool(f["mode"] == "1")])
    case "transfer/downloadLimit", "transfer/uploadLimit":
      let settings = await Common.settings(access)
      let key = name == "transfer/downloadLimit" ? "download" : "upload"
      let isOn = settings[key + "LimitEnabled"]?.boolValue == true
      return .text(200, String(isOn ? Common.bytes(kibibytes: settings[key + "Limit"]?.intValue) : 0))
    case "transfer/setDownloadLimit", "transfer/setUploadLimit":
      let key = name == "transfer/setDownloadLimit" ? "download" : "upload"
      let limit = Int(f["limit"] ?? "") ?? 0
      try await access.call("settings.set", [key + "LimitEnabled": .bool(limit > 0), key + "Limit": .whole(max(limit / 1024, limit > 0 ? 1 : 0))])

    case "torrents/info": return .json(.array(await info(f)))
    case "torrents/count": return .text(200, String(await access.transfers().count))
    case "torrents/properties": return .json(.object(try await properties(try await one(f))))
    case "torrents/trackers": return .json(.array(try await trackers(try await one(f))))
    case "torrents/webseeds":
      let details = try await access.call("torrent.details", ["id": .string(try await one(f).id)])
      return .json(.array((details["webSeeds"]?.arrayValue ?? []).compactMap { seed in seed["url"].map { JSONValue.object(["url": $0]) } }))
    case "torrents/files": return .json(.array(try await files(try await one(f), only: f["indexes"])))
    case "torrents/pieceStates": return .json(.array(try await pieceStates(try await one(f))))
    case "torrents/pieceHashes":
      _ = try await one(f)
      return .json([])
    case "torrents/add": return try await add(request, f)
    case "torrents/delete":
      let ids = try await chosen(f)
      if !ids.isEmpty { try await access.call("torrent.remove", ["ids": .array(ids.map { .string($0.id) }), "deleteData": .bool(f["deleteFiles"] == "true")]) }
    case "torrents/pause", "torrents/stop": try await each(f, "torrent.pause")
    case "torrents/resume", "torrents/start": try await each(f, "torrent.resume")
    case "torrents/recheck": try await each(f, "torrent.recheck")
    case "torrents/reannounce": try await each(f, "torrent.reannounce")
    case "torrents/setForceStart": try await each(f, f["value"] == "true" ? "torrent.forceStart" : "torrent.resume")
    case "torrents/setSuperSeeding":
      let ids = try await chosen(f).map { JSONValue.string($0.id) }
      if !ids.isEmpty { try await access.call("torrent.setSuperSeeding", ["ids": .array(ids), "on": .bool(f["value"] == "true")]) }
    case "torrents/toggleSequentialDownload":
      for transfer in try await chosen(f) { try await access.call("torrent.setSequential", ["ids": [.string(transfer.id)], "on": .bool(!transfer.isSequential)]) }
    case "torrents/toggleFirstLastPiecePrio", "torrents/setAutoManagement":
      // Swirl has neither: it fetches what's played first by itself, and a category's place applies when it's chosen.
      _ = try await chosen(f)
    case "torrents/topPrio", "torrents/bottomPrio", "torrents/increasePrio", "torrents/decreasePrio":
      let step = ["torrents/topPrio": "top", "torrents/bottomPrio": "bottom", "torrents/increasePrio": "up"][name] ?? "down"
      let all = await access.transfers()
      try await Common.move(try await chosen(f, in: all), among: all, step, access: access)
    case "torrents/setLocation":
      guard let location = f["location"], !location.isEmpty else { throw Refusal(.invalid, "Save path cannot be empty") }
      let transfers = try await chosen(f)
      // One batch on the server, which goes on there after it was closed in the middle.
      if !transfers.isEmpty { try await access.call("torrent.move", ["ids": .array(transfers.map { .string($0.id) }), "folder": .string(location)]) }
    case "torrents/rename":
      guard let given = f["name"]?.trimmingCharacters(in: .whitespaces), !given.isEmpty else { throw Refusal(.duplicate, "Incorrect torrent name") }
      try await access.call("torrent.rename", ["id": .string(try await one(f).id), "name": .string(given)])
    case "torrents/renameFile": try await renameFile(f)
    case "torrents/renameFolder": throw Refusal(.duplicate, "Swirl renames a torrent’s files one by one, not its folders.")
    case "torrents/filePrio": try await filePriority(f)
    case "torrents/addTrackers":
      let transfer = try await one(f)
      for url in (f["urls"] ?? "").split(whereSeparator: \.isNewline).map({ $0.trimmingCharacters(in: .whitespaces) }) where !url.isEmpty {
        try await access.call("torrent.addTracker", ["id": .string(transfer.id), "url": .string(url)])
      }
    case "torrents/removeTrackers":
      let transfer = try await one(f)
      let urls = (f["urls"] ?? "").split(separator: "|").map(String.init)
      let known = Common.trackers(try await access.call("torrent.details", ["id": .string(transfer.id)]).objectValue ?? [:]).compactMap { $0["url"]?.stringValue }
      guard urls.contains(where: { known.contains($0) }) else { throw Refusal(.duplicate, "No trackers were removed") }
      for url in urls where known.contains(url) { try await access.call("torrent.removeTracker", ["id": .string(transfer.id), "url": .string(url)]) }
    case "torrents/editTracker":
      let transfer = try await one(f)
      guard let old = f["origUrl"], let new = f["newUrl"], !new.isEmpty else { throw Refusal(.invalid, "Bad Request") }
      try await access.call("trackers.replace", ["old": .string(old), "new": .string(new), "ids": [.string(transfer.id)]])
    case "torrents/setDownloadLimit", "torrents/setUploadLimit":
      let limit = Int64(f["limit"] ?? "") ?? 0
      let isDownload = name == "torrents/setDownloadLimit"
      for transfer in try await chosen(f) {
        let value: JSONValue = limit > 0 ? .whole(limit) : .null
        let other = (isDownload ? transfer.uploadLimit : transfer.downloadLimit).map { JSONValue.whole($0) } ?? .null
        try await access.call(
          "torrent.setLimits", ["id": .string(transfer.id), "download": isDownload ? value : other, "upload": isDownload ? other : value])
      }
    case "torrents/downloadLimit", "torrents/uploadLimit":
      let isDownload = name == "torrents/downloadLimit"
      var result: [String: JSONValue] = [:]
      for transfer in try await chosen(f) { result[transfer.hash] = .whole((isDownload ? transfer.downloadLimit : transfer.uploadLimit) ?? -1) }
      return .json(.object(result))
    case "torrents/setShareLimits":
      let ratio = Double(f["ratioLimit"] ?? "").flatMap { $0 >= 0 ? $0 : nil }
      let minutes = Int(f["seedingTimeLimit"] ?? "").flatMap { $0 >= 0 ? $0 : nil }
      for transfer in try await chosen(f) {
        goals[transfer.id] = (ratio, minutes)
        try await access.call(
          "torrent.setSeedingGoals",
          ["id": .string(transfer.id), "ratio": ratio.map { JSONValue($0) } ?? .null, "minutes": minutes.map { JSONValue.whole($0) } ?? .null])
      }

    case "torrents/categories": return .json(.object(await categoryList()))
    case "torrents/setCategory":
      let transfers = try await chosen(f)
      let given = f["category"] ?? ""
      var arguments: [String: JSONValue] = ["ids": .array(transfers.map { .string($0.id) })]
      if !given.isEmpty {
        guard let found = await category(named: given) else { throw Refusal(.duplicate, "Incorrect category name") }
        arguments["category"] = .string(found)
      }
      if !transfers.isEmpty { try await access.call("category.assign", arguments) }
    case "torrents/createCategory": try await createCategory(f["category"] ?? "", place: f["savePath"] ?? "")
    case "torrents/editCategory", "torrents/removeCategories":
      throw Refusal(.forbidden, "Programs may add categories, but changing or removing them is for Swirl’s apps.")
    case "torrents/tags": return .json(.array(await tags().sorted().map(JSONValue.string)))
    case "torrents/addTags", "torrents/removeTags":
      let names = (f["tags"] ?? "").split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
      let transfers = try await chosen(f)
      guard !transfers.isEmpty else { break }
      let isAdding = name == "torrents/addTags"
      let removing = isAdding ? [] : (names.isEmpty ? Array(Set(transfers.flatMap(\.labels))) : names)
      try await access.call(
        "category.relabel",
        ["ids": .array(transfers.map { .string($0.id) }), "adding": .array((isAdding ? names : []).map(JSONValue.string)), "removing": .array(removing.map(JSONValue.string))])
    case "torrents/createTags":
      // Swirl's labels belong to transfers: one that no transfer has yet appears once one gets it.
      break
    case "torrents/deleteTags":
      let names = (f["tags"] ?? "").split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
      let having = await access.transfers().filter { !Set($0.labels).isDisjoint(with: names) }
      if !having.isEmpty, !names.isEmpty {
        try await access.call("category.relabel", ["ids": .array(having.map { .string($0.id) }), "adding": [], "removing": .array(names.map(JSONValue.string))])
      }

    case "sync/maindata": return .json(.object(await mainData(session: session, rid: Int(f["rid"] ?? "") ?? 0)))
    case "sync/torrentPeers": return .json(.object(try await peers(try await one(f), rid: Int(f["rid"] ?? "") ?? 0)))
    case "log/main", "log/peers":
      // Swirl's log never has names or addresses, and isn't for programs.
      return .json([])
    default: return .text(404, "Not Found")
    }
    return .text(200, "")
  }

  // MARK: Choosing transfers

  /// The transfers of `hashes`: hashes separated by "|", or "all".
  private func chosen(_ f: [String: String], in given: [Transfer]? = nil) async throws(Refusal) -> [Transfer] {
    var all = given ?? []
    if given == nil { all = await access.transfers() }
    note(all)
    guard let text = f["hashes"] ?? f["hash"] else { throw Refusal(.invalid, "Missing hashes") }
    if text.lowercased() == "all" { return all }
    let hashes = text.split(separator: "|").prefix(10_000).map { $0.lowercased() }
    return all.filter { transfer in hashes.contains { transfer.isNamed($0) } }
  }

  /// The one transfer of `hash`.
  private func one(_ f: [String: String]) async throws(Refusal) -> Transfer {
    guard let hash = f["hash"] else { throw Refusal(.invalid, "Missing hash") }
    let all = await access.transfers()
    note(all)
    guard let transfer = all.first(where: { $0.isNamed(hash) }) else { throw Refusal(.notFound, "Torrent hash was not found") }
    return transfer
  }

  private func each(_ f: [String: String], _ method: String) async throws(Refusal) {
    let ids = try await chosen(f).map { JSONValue.string($0.id) }
    guard !ids.isEmpty else { return }
    try await access.call(method, ["ids": .array(ids)])
  }

  private func note(_ transfers: [Transfer]) {
    let now = clock()
    for transfer in transfers where transfer.isActive || transfer.downloadRate > 0 || transfer.uploadRate > 0 { lastActive[transfer.id] = now }
    if lastActive.count > transfers.count + 1_000 {
      let ids = Set(transfers.map(\.id))
      lastActive = lastActive.filter { ids.contains($0.key) }
      goals = goals.filter { ids.contains($0.key) }
    }
  }

  // MARK: torrents/info

  /// qBittorrent 4.6's states, from Swirl's activities.
  static func state(_ t: Transfer) -> String {
    if t.isMoving { return "moving" }
    switch t.activity {
    case "error": return "error"
    case "checking": return t.isComplete ? "checkingUP" : "checkingDL"
    case "fetchingMetadata": return "metaDL"
    case "downloading": return t.isForceStarted ? "forcedDL" : t.isStalled ? "stalledDL" : "downloading"
    case "seeding": return t.isForceStarted ? "forcedUP" : t.uploadRate > 0 ? "uploading" : "stalledUP"
    case "queuedForDownload": return "queuedDL"
    case "queuedForSeeding": return "queuedUP"
    default: return t.isComplete ? "pausedUP" : "pausedDL"
    }
  }

  /// One transfer as `torrents/info` and `sync/maindata` describe it.
  func describe(_ t: Transfer, categories: [String: String], now: Double) -> [String: JSONValue] {
    let content = t.savePath.isEmpty ? t.name : (t.savePath.hasSuffix("/") ? t.savePath : t.savePath + "/") + t.name
    let goal = goals[t.id]
    var object: [String: JSONValue] = [
      "added_on": .whole(Int64(t.addedDate)), "amount_left": .whole(t.left), "auto_tmm": false, "availability": JSONValue(t.availability),
      "category": .string(t.category.flatMap { categories[$0] } ?? ""), "completed": .whole(t.completedSize),
      "completion_on": .whole(Int64(t.completedDate ?? -1)), "content_path": .string(content), "dl_limit": .whole(t.downloadLimit ?? -1),
      "dlspeed": .whole(t.downloadRate), "download_path": "", "downloaded": .whole(t.downloadedTotal), "downloaded_session": 0,
    ]
    let eta: Int64 = t.isComplete ? 8_640_000 : t.eta.map { Int64(min($0, 8_640_000)) } ?? 8_640_000
    object["eta"] = .whole(eta)
    object["f_l_piece_prio"] = false
    object["force_start"] = .bool(t.isForceStarted)
    object["hash"] = .string(t.hash)
    object["infohash_v1"] = .string(t.infoHashV1 ?? "")
    object["infohash_v2"] = .string(t.infoHashV2 ?? "")
    object["isPrivate"] = .bool(t.isPrivate)
    object["last_activity"] = .whole(Int64(lastActive[t.id] ?? t.addedDate))
    object["magnet_uri"] = .string(t.magnetURI)
    object["max_ratio"] = JSONValue(t.ratioLimit ?? -1)
    object["max_seeding_time"] = .whole(goal?.minutes ?? -1)
    object["max_inactive_seeding_time"] = -1
    object["inactive_seeding_time_limit"] = -2
    object["name"] = .string(t.name)
    object["num_complete"] = .whole(t.swarmSeeds ?? t.connectedSeeds)
    object["num_incomplete"] = .whole(t.swarmLeechers ?? t.connectedPeers)
    object["num_leechs"] = .whole(t.connectedPeers)
    object["num_seeds"] = .whole(t.connectedSeeds)
    object["priority"] = .whole(t.isComplete ? 0 : t.queuePosition + 1)
    object["progress"] = JSONValue(t.progress)
    object["ratio"] = JSONValue(min(t.ratio, 9999))
    object["ratio_limit"] = JSONValue(t.ratioLimit ?? -2)
    object["reannounce"] = 0
    object["save_path"] = .string(t.savePath)
    object["seeding_time"] = .whole(Int64(t.completedDate.map { max(now - $0, 0) } ?? 0))
    object["seeding_time_limit"] = .whole(goal?.minutes ?? -2)
    object["seen_complete"] = .whole(Int64(t.isComplete ? now : 0))
    object["seq_dl"] = .bool(t.isSequential)
    object["size"] = .whole(t.wantedSize)
    object["state"] = .string(Self.state(t))
    object["super_seeding"] = .bool(t.isSuperSeeding)
    object["tags"] = .string(t.labels.joined(separator: ", "))
    object["time_active"] = .whole(Int64(max(now - t.addedDate, 0)))
    object["total_size"] = .whole(t.totalSize)
    object["tracker"] = ""
    object["trackers_count"] = .whole(t.trackerHosts.count)
    object["up_limit"] = .whole(t.uploadLimit ?? -1)
    object["uploaded"] = .whole(t.uploadedTotal)
    object["uploaded_session"] = 0
    object["upspeed"] = .whole(t.uploadRate)
    return object
  }

  /// Category IDs by their names, and the other way round.
  private func categoryNames() async -> [String: String] {
    Dictionary(await Common.categories(access).compactMap { category in
      category["id"]?.stringValue.flatMap { id in category["name"]?.stringValue.map { (id, $0) } }
    }) { first, _ in first }
  }

  private func category(named name: String) async -> String? {
    await Common.categories(access).first { $0["name"]?.stringValue == name }?["id"]?.stringValue
  }

  func info(_ f: [String: String]) async -> [JSONValue] {
    let all = await access.transfers()
    note(all)
    let names = await categoryNames()
    let now = clock()
    var chosen = all
    if let hashes = f["hashes"], !hashes.isEmpty, hashes.lowercased() != "all" {
      let wanted = hashes.split(separator: "|").map { $0.lowercased() }
      chosen = chosen.filter { transfer in wanted.contains { transfer.isNamed($0) } }
    }
    if let filter = f["filter"] { chosen = chosen.filter { Self.passes($0, filter) } }
    if let category = f["category"] {
      chosen = chosen.filter { (($0.category.flatMap { names[$0] }) ?? "") == category }
    }
    if let tag = f["tag"] { chosen = chosen.filter { tag.isEmpty ? $0.labels.isEmpty : $0.labels.contains(tag) } }
    var objects = chosen.map { describe($0, categories: names, now: now) }
    if let key = f["sort"], !key.isEmpty {
      objects.sort { Self.before($0[key], $1[key]) }
      if f["reverse"] == "true" { objects.reverse() }
    }
    if let offset = Int(f["offset"] ?? ""), offset != 0 {
      let start = offset < 0 ? max(objects.count + offset, 0) : min(offset, objects.count)
      objects = Array(objects[start...])
    }
    if let limit = Int(f["limit"] ?? ""), limit > 0 { objects = Array(objects.prefix(limit)) }
    return objects.map(JSONValue.object)
  }

  /// `torrents/info`'s filters, with qBittorrent 5's names too.
  static func passes(_ t: Transfer, _ filter: String) -> Bool {
    let state = state(t)
    switch filter {
    case "downloading": return ["downloading", "metaDL", "stalledDL", "checkingDL", "forcedDL", "queuedDL", "pausedDL"].contains(state) && !t.isPaused
    case "seeding": return ["uploading", "stalledUP", "checkingUP", "forcedUP", "queuedUP"].contains(state)
    case "completed": return t.isComplete
    case "paused", "stopped": return t.isPaused
    case "resumed", "running": return !t.isPaused
    case "active": return t.downloadRate > 0 || t.uploadRate > 0
    case "inactive": return t.downloadRate == 0 && t.uploadRate == 0
    case "stalled": return state == "stalledDL" || state == "stalledUP"
    case "stalled_uploading": return state == "stalledUP"
    case "stalled_downloading": return state == "stalledDL"
    case "errored": return state == "error"
    case "checking": return state.hasPrefix("checking")
    case "moving": return state == "moving"
    default: return true
    }
  }

  static func before(_ a: JSONValue?, _ b: JSONValue?) -> Bool {
    switch (a, b) {
    case (.string(let x)?, .string(let y)?): return x.localizedStandardCompare(y) == .orderedAscending
    case (.bool(let x)?, .bool(let y)?): return !x && y
    default: return (a?.doubleValue ?? 0) < (b?.doubleValue ?? 0)
    }
  }

  // MARK: One transfer

  func properties(_ t: Transfer) async throws(Refusal) -> [String: JSONValue] {
    let details = try await access.call("torrent.details", ["id": .string(t.id)])
    let now = clock()
    let trackers = Common.trackers(details.objectValue ?? [:])
    let reannounce = trackers.compactMap { $0["nextAnnounce"]?.doubleValue }.min().map { max($0 - now, 0) } ?? 0
    let seconds = max(now - t.addedDate, 1)
    var object: [String: JSONValue] = [
      "save_path": .string(t.savePath), "creation_date": .whole(Int64(details["creationDate"]?.doubleValue ?? -1)),
      "piece_size": .whole(details["pieceLength"]?.intValue ?? details["pieces"]?["pieceLength"]?.intValue ?? -1),
      "comment": .string(details["comment"]?.stringValue ?? ""), "total_wasted": .whole(Int64(details["wastedBytes"]?.doubleValue ?? 0)),
      "total_uploaded": .whole(t.uploadedTotal), "total_uploaded_session": 0, "total_downloaded": .whole(t.downloadedTotal),
      "total_downloaded_session": 0, "up_limit": .whole(t.uploadLimit ?? -1), "dl_limit": .whole(t.downloadLimit ?? -1),
    ]
    object["time_elapsed"] = .whole(Int64(seconds))
    object["seeding_time"] = .whole(Int64(t.completedDate.map { max(now - $0, 0) } ?? 0))
    object["nb_connections"] = .whole(t.connectedPeers + t.connectedSeeds)
    object["nb_connections_limit"] = .whole((await Common.settings(access))["maxConnectionsPerTorrent"]?.intValue ?? 50)
    object["share_ratio"] = JSONValue(min(t.ratio, 9999))
    object["addition_date"] = .whole(Int64(t.addedDate))
    object["completion_date"] = .whole(Int64(t.completedDate ?? -1))
    object["created_by"] = .string(details["createdBy"]?.stringValue ?? "")
    object["dl_speed_avg"] = .whole(Int64(Double(t.downloadedTotal) / seconds))
    object["dl_speed"] = .whole(t.downloadRate)
    object["eta"] = .whole(t.isComplete ? 8_640_000 : t.eta.map { Int64(min($0, 8_640_000)) } ?? 8_640_000)
    object["last_seen"] = .whole(Int64(t.isComplete ? now : -1))
    object["peers"] = .whole(t.connectedPeers)
    object["peers_total"] = .whole(t.swarmLeechers ?? t.connectedPeers)
    object["pieces_have"] = .whole(details["pieces"]?["verified"]?.intValue ?? 0)
    object["pieces_num"] = .whole(details["pieces"]?["pieceCount"]?.intValue ?? 0)
    object["reannounce"] = .whole(Int64(reannounce))
    object["seeds"] = .whole(t.connectedSeeds)
    object["seeds_total"] = .whole(t.swarmSeeds ?? t.connectedSeeds)
    object["total_size"] = .whole(t.totalSize)
    object["up_speed_avg"] = .whole(Int64(Double(t.uploadedTotal) / seconds))
    object["up_speed"] = .whole(t.uploadRate)
    object["isPrivate"] = .bool(t.isPrivate)
    object["hash"] = .string(t.hash)
    object["infohash_v1"] = .string(t.infoHashV1 ?? "")
    object["infohash_v2"] = .string(t.infoHashV2 ?? "")
    object["name"] = .string(t.name)
    object["download_path"] = ""
    return object
  }

  /// The DHT, PeX and LSD first, as qBittorrent lists them, then the trackers. Status: 0 off, 1 not contacted yet, 2 working,
  /// 3 asking now, 4 not working.
  func trackers(_ t: Transfer) async throws(Refusal) -> [JSONValue] {
    let details = try await access.call("torrent.details", ["id": .string(t.id)])
    let settings = await Common.settings(access)
    func pseudo(_ url: String, _ key: String) -> JSONValue {
      let isOn = !t.isPrivate && settings[key]?.boolValue == true
      return [
        "url": .string(url), "status": .whole(isOn ? 2 : 0), "tier": -1, "num_peers": 0, "num_seeds": 0, "num_leeches": 0, "num_downloaded": 0,
        "msg": .string(t.isPrivate ? "This torrent is private" : ""),
      ]
    }
    var result = [pseudo("** [DHT] **", "dhtEnabled"), pseudo("** [PeX] **", "pexEnabled"), pseudo("** [LSD] **", "lpdEnabled")]
    for tracker in Common.trackers(details.objectValue ?? [:]) {
      let status: Int =
        switch tracker["state"]?.stringValue {
        case "working": 2
        case "updating": 3
        case "failed": 4
        case "disabled": 0
        default: 1
        }
      result.append([
        "url": .string(tracker["url"]?.stringValue ?? ""), "status": .whole(status), "tier": .whole(tracker["tier"]?.intValue ?? 0),
        "num_peers": .whole(tracker["peersReceived"]?.intValue ?? 0), "num_seeds": .whole(tracker["seeders"]?.intValue ?? -1),
        "num_leeches": .whole(tracker["leechers"]?.intValue ?? -1), "num_downloaded": .whole(tracker["downloaded"]?.intValue ?? -1),
        "msg": .string(tracker["message"]?.stringValue ?? tracker["warning"]?.stringValue ?? ""),
      ])
    }
    return result
  }

  /// Files with qBittorrent's priorities (0 skipped, 1 normal, 6 high, 7 highest) and the pieces each one is in.
  func files(_ t: Transfer, only indexes: String?) async throws(Refusal) -> [JSONValue] {
    let details = try await access.call("torrent.details", ["id": .string(t.id)])
    let files = Common.files(details.objectValue ?? [:])
    let pieceLength = Int64(details["pieceLength"]?.intValue ?? details["pieces"]?["pieceLength"]?.intValue ?? 0)
    let availability = details["pieces"]?["availability"]?.arrayValue?.compactMap(\.intValue) ?? []
    let wanted = indexes.map { Set($0.split(separator: "|").compactMap { Int($0) }) }
    var offset: Int64 = 0
    var result: [JSONValue] = []
    for file in files {
      let index = file["index"]?.intValue ?? 0
      let length = Int64(file["length"]?.doubleValue ?? 0)
      let first = pieceLength > 0 ? Int(offset / pieceLength) : 0
      let last = pieceLength > 0 ? Int(max(offset + length - 1, offset) / pieceLength) : 0
      offset += length
      if let wanted, !wanted.contains(index) { continue }
      let swirl = file["priority"]?.intValue ?? 4
      let progress = file["progress"]?.doubleValue ?? 0
      let inFile = availability.indices.contains(first) && availability.indices.contains(last) ? Array(availability[first...last]) : []
      result.append([
        "index": .whole(index), "name": .string(Common.fileName(file, transfer: t, count: files.count)), "size": .whole(length),
        "progress": JSONValue(progress), "priority": .whole(swirl == 0 ? 0 : swirl >= 7 ? 7 : swirl == 6 ? 6 : 1), "is_seed": .bool(progress >= 1),
        "piece_range": [.whole(first), .whole(last)], "availability": JSONValue(inFile.isEmpty ? -1 : Double(inFile.min() ?? 0)),
      ])
    }
    return result
  }

  /// Each piece: 0 missing, 1 on its way, 2 there.
  func pieceStates(_ t: Transfer) async throws(Refusal) -> [JSONValue] {
    let details = try await access.call("torrent.details", ["id": .string(t.id)])
    guard let pieces = details["pieces"], let count = pieces["pieceCount"]?.intValue, count > 0, count <= 4 << 20 else { return [] }
    let have = pieces["have"]?.bytesValue ?? Data()
    let downloading = Set((pieces["downloading"]?.objectValue ?? [:]).keys.compactMap { Int($0) })
    return (0..<count).map { piece -> JSONValue in
      let byte = piece / 8
      if byte < have.count, have[have.startIndex + byte] & (0x80 >> UInt8(piece % 8)) != 0 { return 2 }
      return downloading.contains(piece) ? 1 : 0
    }
  }

  func peers(_ t: Transfer, rid: Int) async throws(Refusal) -> [String: JSONValue] {
    let details = try await access.call("torrent.details", ["id": .string(t.id)])
    var peers: [String: JSONValue] = [:]
    for peer in (details["peers"]?.arrayValue ?? []).compactMap(\.objectValue) {
      let address = peer["address"]?.stringValue ?? ""
      let host = Gate.host(ofNode: address)
      let port = address.split(separator: ":").last.flatMap { Int($0) } ?? 0
      peers[address] = [
        "client": .string(peer["client"]?.stringValue ?? ""), "connection": .string(peer["isUTP"]?.boolValue == true ? "μTP" : "BT"), "country": "",
        "country_code": "", "dl_speed": .whole(Int64(peer["downloadRate"]?.doubleValue ?? 0)), "downloaded": .whole(Int64(peer["downloaded"]?.doubleValue ?? 0)),
        "files": "", "flags": .string(peer["flags"]?.stringValue ?? ""), "flags_desc": "", "ip": .string(host), "port": .whole(port),
        "progress": JSONValue(peer["progress"]?.doubleValue ?? 0), "relevance": 1, "up_speed": .whole(Int64(peer["uploadRate"]?.doubleValue ?? 0)),
        "uploaded": .whole(Int64(peer["uploaded"]?.doubleValue ?? 0)),
      ]
    }
    // Every answer is whole: peers change too often for their differences to be worth it. The rid is the program's, and may be
    // any number.
    return ["rid": .whole(min(max(rid, 0), Int(Int32.max)) + 1), "full_update": true, "peers": .object(peers), "show_flags": true]
  }

  func renameFile(_ f: [String: String]) async throws(Refusal) {
    let transfer = try await one(f)
    guard let old = f["oldPath"], let new = f["newPath"], !new.isEmpty else { throw Refusal(.invalid, "Missing oldPath or newPath") }
    let files = Common.files(try await access.call("torrent.details", ["id": .string(transfer.id)]).objectValue ?? [:])
    guard let file = files.first(where: { Common.fileName($0, transfer: transfer, count: files.count) == old }), let index = file["index"]?.intValue else {
      throw Refusal(.duplicate, "Invalid file path")
    }
    let oldFolder = old.split(separator: "/").dropLast(), newFolder = new.split(separator: "/").dropLast()
    guard oldFolder.elementsEqual(newFolder), let name = new.split(separator: "/").last.map(String.init), name != ".", name != ".." else {
      throw Refusal(.duplicate, "Swirl renames a file in its folder: it doesn’t move it to another.")
    }
    try await access.call("torrent.renameFile", ["id": .string(transfer.id), "index": .whole(index), "name": .string(name)])
  }

  func filePriority(_ f: [String: String]) async throws(Refusal) {
    let transfer = try await one(f)
    guard let given = Int(f["priority"] ?? ""), [0, 1, 6, 7].contains(given) else { throw Refusal(.invalid, "Priority is not valid") }
    guard transfer.hasMetadata else { throw Refusal(.duplicate, "Torrent's metadata has not yet downloaded") }
    let indexes = (f["id"] ?? "").split(separator: "|").compactMap { Int($0) }
    guard !indexes.isEmpty, indexes.allSatisfy({ $0 >= 0 }) else { throw Refusal(.invalid, "File IDs are not valid") }
    let priority = given == 1 ? 4 : given
    var priorities: [String: JSONValue] = [:]
    for index in indexes { priorities[String(index)] = .whole(priority) }
    try await access.call("torrent.setFilePriorities", ["id": .string(transfer.id), "priorities": .object(priorities)])
  }

  // MARK: Adding

  func add(_ request: HTTPRequest, _ f: [String: String]) async throws(Refusal) -> HTTPResponse {
    var options: [String: JSONValue] = [:]
    if let folder = f["savepath"], !folder.isEmpty {
      options["save"] = ["folder": .string(folder)]
      options["placeIsChosen"] = true
    }
    if let paused = f["paused"] ?? f["stopped"] { options["paused"] = .bool(paused == "true") }
    if f["skip_checking"] == "true" { options["skipHashCheck"] = true }
    if f["sequentialDownload"] == "true" { options["sequential"] = true }
    let tags = (f["tags"] ?? "").split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    if !tags.isEmpty { options["labels"] = .array(tags.map(JSONValue.string)) }
    if let name = f["category"], !name.isEmpty {
      if let id = await category(named: name) {
        options["category"] = .string(id)
      } else if access.allows(.control) {
        // qBittorrent makes a category that a new torrent names.
        try await createCategory(name, place: "")
        if let id = await category(named: name) { options["category"] = .string(id) }
      }
    }
    var added: [String] = []
    var failures = 0
    var lastProblem: Refusal?
    for part in request.files.prefix(64) where part.name == "torrents" {
      do throws(Refusal) {
        let inspected = try await access.call("torrent.inspect", ["base64": .string(part.data.base64EncodedString())])
        guard let token = inspected["token"]?.stringValue else { throw Refusal(.invalid, "Torrent file is not valid") }
        var arguments = options
        arguments["token"] = .string(token)
        let answer = try await access.call("torrent.add", arguments)
        if let id = answer["id"]?.stringValue { added.append(id) }
      } catch {
        if error.kind == .forbidden || error.kind == .forbiddenFolder { throw error }
        failures += 1
        lastProblem = error
      }
    }
    let links = (f["urls"] ?? "").split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    for link in links.prefix(256) {
      var arguments = options
      do throws(Refusal) {
        if link.lowercased().hasPrefix("magnet:") {
          arguments["uri"] = .string(link)
          if let id = try await access.call("torrent.addMagnet", arguments)["id"]?.stringValue { added.append(id) }
        } else if link.lowercased().hasPrefix("http://") || link.lowercased().hasPrefix("https://") {
          // The engine fetches it along its own route, as a link pasted into the apps.
          arguments["url"] = .string(link)
          arguments["as"] = "torrent"
          if let cookie = f["cookie"], !cookie.isEmpty { arguments["cookies"] = .string(cookie) }
          try await access.call("web.open", arguments)
        } else if link.count == 40 || link.count == 32, link.allSatisfy(\.isLetter) || link.allSatisfy(\.isHexDigit) {
          arguments["uri"] = .string("magnet:?xt=urn:btih:" + link)
          if let id = try await access.call("torrent.addMagnet", arguments)["id"]?.stringValue { added.append(id) }
        } else {
          failures += 1
        }
      } catch {
        if error.kind == .forbidden || error.kind == .forbiddenFolder { throw error }
        failures += 1
        lastProblem = error
      }
    }
    guard !(request.files.isEmpty && links.isEmpty), failures == 0 || !added.isEmpty || links.contains(where: { !$0.lowercased().hasPrefix("magnet:") }) else {
      return lastProblem?.kind == .invalid ? .text(415, "Torrent file is not valid") : .text(200, "Fails.")
    }
    // What the form says beyond the options of adding.
    for id in added {
      let target = JSONValue.string(id)
      let download = Int64(f["dlLimit"] ?? "").flatMap { $0 > 0 ? $0 : nil }
      let upload = Int64(f["upLimit"] ?? "").flatMap { $0 > 0 ? $0 : nil }
      if download != nil || upload != nil {
        _ = try? await access.call(
          "torrent.setLimits", ["id": target, "download": download.map { JSONValue.whole($0) } ?? .null, "upload": upload.map { JSONValue.whole($0) } ?? .null])
      }
      let ratio = Double(f["ratioLimit"] ?? "").flatMap { $0 >= 0 ? $0 : nil }
      let minutes = Int(f["seedingTimeLimit"] ?? "").flatMap { $0 >= 0 ? $0 : nil }
      if ratio != nil || minutes != nil {
        goals[id] = (ratio, minutes)
        _ = try? await access.call(
          "torrent.setSeedingGoals", ["id": target, "ratio": ratio.map { JSONValue($0) } ?? .null, "minutes": minutes.map { JSONValue.whole($0) } ?? .null])
      }
      if let name = f["rename"], !name.isEmpty { _ = try? await access.call("torrent.rename", ["id": target, "name": .string(name)]) }
      if f["addToTopOfQueue"] == "true" { _ = try? await access.call("torrent.moveInQueue", ["ids": [target], "to": 0]) }
    }
    return .text(200, "Ok.")
  }

  // MARK: Categories and tags

  func categoryList() async -> [String: JSONValue] {
    var result: [String: JSONValue] = [:]
    for category in await Common.categories(access) {
      guard let name = category["name"]?.stringValue, result[name] == nil else { continue }
      result[name] = ["name": .string(name), "savePath": .string(Common.folder(of: category) ?? ""), "download_path": ""]
    }
    return result
  }

  /// A new category of Swirl's, with a place on the server if one is given, which has to be inside the allowed folders.
  func createCategory(_ name: String, place: String) async throws(Refusal) {
    let trimmed = name.trimmingCharacters(in: .whitespaces)
    guard !trimmed.isEmpty, trimmed.count <= 128, !trimmed.hasPrefix("/"), !trimmed.hasSuffix("/"), !trimmed.contains("//"),
      trimmed.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) })
    else { throw Refusal(.invalid, "Incorrect category name") }
    guard await category(named: trimmed) == nil else { throw Refusal(.duplicate, "Unable to create category") }
    if !place.isEmpty, access.folder(place) == nil { throw Refusal(.forbiddenFolder, "That folder isn’t one of the folders Swirl allows here.") }
    var category = try await access.call("category.add", ["name": .string(trimmed)]).objectValue ?? [:]
    guard !place.isEmpty else { return }
    category["place"] = ["folder": .string(place)]
    try await access.call("category.save", ["category": .object(category)])
  }

  func tags() async -> Set<String> {
    let update = await access.state("update")
    var names = Set((update["labels"]?.arrayValue ?? []).compactMap { $0["name"]?.stringValue })
    if names.isEmpty { names = Set(await access.transfers().flatMap(\.labels)) }
    return names
  }

  // MARK: Transfer and session

  private func isAlternative() async -> Bool {
    if let active = await access.state("update")["statistics"]?["alternativeSpeedsActive"]?.boolValue { return active }
    return (await Common.settings(access))["alternativeSpeedsEnabled"]?.boolValue ?? false
  }

  func transferInfo() async -> [String: JSONValue] {
    let statistics = await access.state("update")["statistics"]?.objectValue ?? [:]
    let settings = await Common.settings(access)
    let alternative = statistics["alternativeSpeedsActive"]?.boolValue ?? settings["alternativeSpeedsEnabled"]?.boolValue ?? false
    func limit(_ key: String) -> JSONValue {
      if alternative { return .whole(Common.bytes(kibibytes: settings["alternative" + key.capitalized + "Limit"]?.intValue)) }
      return .whole(settings[key + "LimitEnabled"]?.boolValue == true ? Common.bytes(kibibytes: settings[key + "Limit"]?.intValue) : 0)
    }
    func bytes(_ key: String) -> JSONValue { .whole(Int64(statistics[key]?.doubleValue ?? 0)) }
    return [
      "dl_info_speed": bytes("downloadRate"), "dl_info_data": bytes("sessionDownloaded"), "up_info_speed": bytes("uploadRate"),
      "up_info_data": bytes("sessionUploaded"), "dl_rate_limit": limit("download"), "up_rate_limit": limit("upload"),
      "dht_nodes": .whole(statistics["dhtNodes"]?.intValue ?? 0), "connection_status": .string(Self.connection(statistics)),
    ]
  }

  /// "connected", "firewalled" or "disconnected", from Swirl's connection check and whether it listens at all.
  static func connection(_ statistics: [String: JSONValue]) -> String {
    guard statistics["isListening"]?.boolValue != false else { return "disconnected" }
    switch statistics["reachability"]?["verdict"]?.stringValue {
    case "good": return "connected"
    case "limited", "notWorking": return "firewalled"
    default: return statistics["route"]?["acceptsIncoming"]?.boolValue == false ? "firewalled" : "connected"
    }
  }

  func serverState() async -> [String: JSONValue] {
    var state = await transferInfo()
    let statistics = await access.state("update")["statistics"]?.objectValue ?? [:]
    let downloaded = statistics["allTimeDownloaded"]?.doubleValue ?? 0, uploaded = statistics["allTimeUploaded"]?.doubleValue ?? 0
    let folder = (await Common.settings(access))["downloadFolderPath"]?.stringValue ?? access.engine.folders.first ?? "/"
    state["alltime_dl"] = .whole(Int64(downloaded))
    state["alltime_ul"] = .whole(Int64(uploaded))
    state["average_time_queue"] = 0
    state["free_space_on_disk"] = .whole(access.engine.space(at: folder)?.free ?? 0)
    state["global_ratio"] = .string(String(format: "%.2f", downloaded > 0 ? uploaded / downloaded : 0))
    state["queued_io_jobs"] = 0
    state["queueing"] = true
    state["read_cache_hits"] = "0"
    state["read_cache_overload"] = "0"
    state["refresh_interval"] = 1500
    state["total_buffers_size"] = 0
    state["total_peer_connections"] = .whole(statistics["connectedPeers"]?.intValue ?? 0)
    state["total_queued_size"] = 0
    state["total_wasted_session"] = 0
    state["use_alt_speed_limits"] = .bool(await isAlternative())
    state["use_subcategories"] = false
    state["write_cache_overload"] = "0"
    let reachability = statistics["reachability"]
    state["last_external_address_v4"] = .string(reachability?["outsideIPv4"]?.stringValue ?? "")
    state["last_external_address_v6"] = .string(reachability?["outsideIPv6"]?.stringValue ?? "")
    return state
  }

  // MARK: sync/maindata

  /// Everything at once for a new `rid`, and afterwards only what changed since the `rid` that the session was given last. A
  /// `rid` that isn't that one gets everything again.
  func mainData(session id: String, rid: Int) async -> [String: JSONValue] {
    let all = await access.transfers()
    note(all)
    let names = await categoryNames()
    let now = clock()
    var torrents: [String: [String: JSONValue]] = [:]
    for transfer in all { torrents[transfer.hash] = describe(transfer, categories: names, now: now) }
    let snapshot = Snapshot(torrents: torrents, categories: await categoryList(), tags: await tags(), server: await serverState())
    var session = sessions[id] ?? Session(lastUse: now)
    let previous = session.rid == rid && rid > 0 ? session.sent : nil
    session.rid += 1
    session.sent = snapshot
    session.lastUse = now
    if sessions[id] != nil { sessions[id] = session }
    var result: [String: JSONValue] = ["rid": .whole(session.rid)]
    guard let previous else {
      result["full_update"] = true
      result["torrents"] = .object(torrents.mapValues(JSONValue.object))
      result["categories"] = .object(snapshot.categories)
      result["tags"] = .array(snapshot.tags.sorted().map(JSONValue.string))
      result["server_state"] = .object(snapshot.server)
      return result
    }
    var changed: [String: JSONValue] = [:]
    for (hash, object) in torrents {
      guard let before = previous.torrents[hash] else {
        changed[hash] = .object(object)
        continue
      }
      let difference = object.filter { before[$0.key] != $0.value }
      if !difference.isEmpty { changed[hash] = .object(difference) }
    }
    if !changed.isEmpty { result["torrents"] = .object(changed) }
    let gone = previous.torrents.keys.filter { torrents[$0] == nil }
    if !gone.isEmpty { result["torrents_removed"] = .array(gone.sorted().map(JSONValue.string)) }
    let categories = snapshot.categories.filter { previous.categories[$0.key] != $0.value }
    if !categories.isEmpty { result["categories"] = .object(categories) }
    let removedCategories = previous.categories.keys.filter { snapshot.categories[$0] == nil }
    if !removedCategories.isEmpty { result["categories_removed"] = .array(removedCategories.sorted().map(JSONValue.string)) }
    let newTags = snapshot.tags.subtracting(previous.tags)
    if !newTags.isEmpty { result["tags"] = .array(newTags.sorted().map(JSONValue.string)) }
    let goneTags = previous.tags.subtracting(snapshot.tags)
    if !goneTags.isEmpty { result["tags_removed"] = .array(goneTags.sorted().map(JSONValue.string)) }
    let server = snapshot.server.filter { previous.server[$0.key] != $0.value }
    if !server.isEmpty { result["server_state"] = .object(server) }
    return result
  }

  // MARK: Preferences

  /// qBittorrent's preferences as Swirl's settings have them. Speeds are bytes a second, 0 for none.
  func preferences(_ s: [String: JSONValue]) -> [String: JSONValue] {
    func flag(_ key: String) -> JSONValue { .bool(s[key]?.boolValue ?? false) }
    func whole(_ key: String, _ usual: Int = 0) -> JSONValue { .whole(s[key]?.intValue ?? usual) }
    func speed(_ key: String, enabled: String?) -> JSONValue {
      guard enabled.map({ s[$0]?.boolValue == true }) ?? true else { return 0 }
      return .whole(Common.bytes(kibibytes: s[key]?.intValue))
    }
    let encryption: Int =
      switch s["encryption"]?.stringValue {
      case "require": 1
      case "disabled": 2
      default: 0
      }
    let unfinished = s["disk"]?["unfinishedFolder"]?.stringValue
    let start = s["scheduleStart"]?.intValue ?? 540, end = s["scheduleEnd"]?.intValue ?? 1020
    let days = Set((s["scheduleDays"]?.arrayValue ?? []).compactMap(\.intValue))
    let weekdays: Set<Int> = [2, 3, 4, 5, 6], weekend: Set<Int> = [1, 7]
    let scheduleDays: Int =
      if days.isEmpty || days.count == 7 { 0 } else if days == weekdays { 1 } else if days == weekend { 2 } else if days.count == 1, let day = days.first {
        day == 1 ? 9 : day + 1
      } else { 0 }
    let trackers = s["trackers"]
    let lists = (s["blocklists"]?["lists"]?.arrayValue ?? []).compactMap(\.objectValue)
    var p: [String: JSONValue] = [
      "locale": "en", "save_path": .string(s["downloadFolderPath"]?.stringValue ?? access.engine.folders.first ?? ""),
      "temp_path_enabled": .bool(unfinished != nil), "temp_path": .string(unfinished ?? ""), "incomplete_files_ext": .bool(s["disk"]?["partEnding"] != nil),
      "preallocate_all": .bool(s["disk"]?["reservation"]?.stringValue == "full"), "create_subfolder_enabled": true, "start_paused_enabled": false,
      "auto_tmm_enabled": false, "torrent_changed_tmm_enabled": false, "save_path_changed_tmm_enabled": false, "category_changed_tmm_enabled": false,
    ]
    p["dl_limit"] = speed("downloadLimit", enabled: "downloadLimitEnabled")
    p["up_limit"] = speed("uploadLimit", enabled: "uploadLimitEnabled")
    p["alt_dl_limit"] = speed("alternativeDownloadLimit", enabled: nil)
    p["alt_up_limit"] = speed("alternativeUploadLimit", enabled: nil)
    p["scheduler_enabled"] = flag("scheduleEnabled")
    p["schedule_from_hour"] = .whole(start / 60)
    p["schedule_from_min"] = .whole(start % 60)
    p["schedule_to_hour"] = .whole(end / 60)
    p["schedule_to_min"] = .whole(end % 60)
    p["scheduler_days"] = .whole(scheduleDays)
    p["listen_port"] = whole("listenPort", 51413)
    p["random_port"] = flag("randomizePort")
    p["upnp"] = flag("portMapping")
    p["max_connec"] = whole("maxConnections", 200)
    p["max_connec_per_torrent"] = whole("maxConnectionsPerTorrent", 50)
    p["max_uploads"] = whole("uploadSlots", 20)
    p["max_uploads_per_torrent"] = whole("uploadSlots", 4)
    p["dht"] = flag("dhtEnabled")
    p["pex"] = flag("pexEnabled")
    p["lsd"] = flag("lpdEnabled")
    p["encryption"] = .whole(encryption)
    p["anonymous_mode"] = flag("lessToRecognize")
    p["queueing_enabled"] = true
    p["max_active_downloads"] = whole("maxActiveDownloads", 3)
    p["max_active_uploads"] = whole("maxActiveSeeds", 3)
    p["max_active_torrents"] = whole("maxActiveTorrents", 5)
    p["dont_count_slow_torrents"] = .bool(s["queue"]?["slow"]?["isEnabled"]?.boolValue ?? false)
    p["max_ratio_enabled"] = flag("ratioLimitEnabled")
    p["max_ratio"] = JSONValue(s["ratioLimit"]?.doubleValue ?? 2)
    p["max_ratio_act"] = 0
    p["max_seeding_time_enabled"] = flag("seedTimeLimitEnabled")
    p["max_seeding_time"] = whole("seedTimeLimitMinutes", 1440)
    p["add_trackers_enabled"] = .bool(trackers?["addsExtraTrackers"]?.boolValue ?? false)
    p["add_trackers"] = .string((trackers?["extraTrackers"]?.arrayValue ?? []).compactMap(\.stringValue).joined(separator: "\n"))
    p["announce_to_all_tiers"] = flag("announceToAllTiers")
    p["ip_filter_enabled"] = .bool(lists.contains { $0["isEnabled"]?.boolValue == true })
    p["ip_filter_path"] = ""
    p["ip_filter_trackers"] = .bool(s["blocklists"]?["appliesToServers"]?.boolValue ?? false)
    p["banned_IPs"] = ""
    p["bittorrent_protocol"] = .whole(s["peerTransport"]?.stringValue == "onlyTCP" ? 1 : 0)
    p["web_ui_port"] = .whole(Int(settings.addresses.first?.port ?? 8080))
    p["web_ui_username"] = .string(settings.user)
    p["bypass_local_auth"] = false
    p["bypass_auth_subnet_whitelist_enabled"] = false
    p["web_ui_csrf_protection_enabled"] = true
    p["web_ui_host_header_validation_enabled"] = true
    p["use_https"] = false
    p["alternative_webui_enabled"] = false
    p["mail_notification_enabled"] = false
    p["autorun_enabled"] = false
    p["dyndns_enabled"] = false
    p["rss_processing_enabled"] = false
    p["rss_auto_downloading_enabled"] = false
    p["export_dir"] = ""
    p["export_dir_fin"] = ""
    p["proxy_type"] = .whole(s["route"]?["proxy"] == nil ? 0 : 5)
    return p
  }

  /// qBittorrent's names of the preferences that programs may change, the speed limits, with Swirl's and their unit.
  static let speedPreferences: [String: (key: String, enabled: String?)] = [
    "dl_limit": ("downloadLimit", "downloadLimitEnabled"), "up_limit": ("uploadLimit", "uploadLimitEnabled"),
    "alt_dl_limit": ("alternativeDownloadLimit", nil), "alt_up_limit": ("alternativeUploadLimit", nil),
  ]

  /// Changes the speed limits. Another preference that would change is refused, as managing the server; one that stays as it
  /// is passes.
  func setPreferences(_ text: String) async throws(Refusal) {
    guard let given = try? JSONValue(parsing: Data(text.utf8), depth: 8), case .object(let values) = given else {
      throw Refusal(.invalid, "The preferences aren’t JSON.")
    }
    let current = preferences(await Common.settings(access))
    var changes: [String: JSONValue] = [:]
    for (key, value) in values {
      if let speed = Self.speedPreferences[key], let bytes = value.intValue {
        let kibibytes = bytes > 0 ? max(bytes / 1024, 1) : 0
        if let enabled = speed.enabled {
          changes[enabled] = .bool(bytes > 0)
          if bytes > 0 { changes[speed.key] = .whole(kibibytes) }
        } else {
          changes[speed.key] = .whole(kibibytes)
        }
        continue
      }
      guard let now = current[key], now != value else { continue }
      if let old = now.doubleValue, let new = value.doubleValue, old == new { continue }
      throw Refusal(.forbidden, "Programs may only change Swirl’s speed limits: \(key) is for Swirl’s apps.")
    }
    if !changes.isEmpty { try await access.call("settings.set", changes) }
  }
}
