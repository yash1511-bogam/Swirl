import Foundation
import RemoteKit
import ServerCore

/// Transmission's RPC (its rpc-spec.md, protocol 17 of Transmission 4.0), for the programs made for Transmission: an HTTP
/// POST of `{"method", "arguments", "tag"}` to `/transmission/rpc`, with Basic authentication and the
/// `X-Transmission-Session-Id` that a 409 hands out, so that no website can send a request in the name of someone's browser.
/// Every method maps to the Android bridge's (Docs/MOBILE.md); what Swirl has no equivalent for is answered the way
/// Transmission answers when it's off or empty, and Docs/SERVER.md lists it.
public actor TransmissionService: CompatibilityInterface {
  public nonisolated let kind = CompatibilitySettings.Kind.transmission
  let settings: CompatibilitySettings.Interface
  let gate: Gate
  let access: EngineAccess
  /// Handed out with every 409 and asked for with every call. It's new at every start.
  public nonisolated let sessionID = Password.token(48)
  private let signInKey = SignInKey()
  /// Authorization headers that were right, by their mark, with their last use: Basic authentication comes with every request,
  /// and scrypt is for the first one only.
  private var signIns: [Data: Double] = [:]
  private var waits = Waits()
  private var rate = RequestRate()
  private let started: Double

  /// Transmission's numbers for transfers, which it hands out in order and keeps while it runs.
  private var numbers: [String: Int] = [:]
  private var byNumber: [Int: String] = [:]
  private var nextNumber = 1
  private var listed: Set<String> = []
  private var removed: [(number: Int, time: Double)] = []
  private var lastActive: [String: Double] = [:]
  /// Seeding goals set through this interface, since a transfer's snapshot only has its ratio.
  private var goals: [String: (ratio: Double?, minutes: Int?)] = [:]

  /// The seconds since 1970.
  let clock: @Sendable () -> Double

  public init(
    settings: CompatibilitySettings.Interface, engine: any CompatibilityEngine, ownNames: [String], networks: @escaping @Sendable () -> [Gate.Network],
    clock: @escaping @Sendable () -> Double = wallClock
  ) {
    self.clock = clock
    started = clock()
    self.settings = settings
    gate = Gate(settings, ownNames: ownNames, networks: networks)
    access = EngineAccess(engine: engine, rights: settings.rights)
  }

  // MARK: HTTP

  public func open(_ head: HTTPRequestHead, peer: String) async -> Opening {
    let path = head.path.hasSuffix("/") && head.path.count > 1 ? String(head.path.dropLast()) : head.path
    let client: String
    switch gate.decide(peer: peer, headers: head.headers) {
    case .allowed(let who, _): client = who
    case .outside, .unnamedProxy:
      return .answer(Self.page(403, "Forbidden", "Unauthorized IP Address. Swirl only answers the home network, or an encrypted address in front of it."))
    case .wrongHost:
      return .answer(
        Self.page(421, "Misdirected Request", "Transmission received your request, but the hostname was unrecognized. Add it to hosts in [compatibility.transmission]."))
    }
    let now = clock()
    guard rate.take(client, now: now) else { return .answer(Self.retry(429, after: 5, "Too many requests.")) }
    if let wait = waits.waiting(client, now: now) {
      return .answer(Self.retry(403, after: wait, "Too many unsuccessful login attempts. Try again in \(Int(wait.rounded(.up))) seconds."))
    }
    switch await signIn(head.headers["authorization"], client: client, now: now) {
    case .right: break
    case .busy: return .answer(Self.retry(503, after: 1, "Busy: try again in a moment."))
    case .wrong:
      var response = Self.page(401, "Unauthorized", "Unauthorized User")
      response.add("WWW-Authenticate", "Basic realm=\"Transmission\", charset=\"UTF-8\"")
      return .answer(response)
    }
    guard path == "/transmission/rpc" || path == "/rpc" else {
      return .answer(Self.page(404, "Not Found", "Swirl has no Transmission web interface. Use Swirl’s apps, or a program made for Transmission."))
    }
    guard head.method == "POST" || head.method == "GET" else { return .answer(.text(405, "Method Not Allowed")) }
    guard head.headers["x-transmission-session-id"] == sessionID, head.method == "POST" else {
      var response = Self.page(
        409, "Conflict",
        "Your request had an invalid session-id header.</p><p>To fix this, follow these steps:<ol><li>When reading a response, get its X-Transmission-Session-Id header and remember it<li>Add the updated header to your outgoing requests<li>When you get this 409 error message, resend your request with the updated header</ol>")
      response.add("X-Transmission-Session-Id", sessionID)
      return .answer(response)
    }
    if head.headers["transfer-encoding"] != nil { return .answer(.text(411, "Send the request with a Content-Length.")) }
    guard let length = Common.contentLength(head) else { return .answer(.text(400, "Bad Request")) }
    guard length <= largestBody else { return .answer(.text(413, "The request is larger than Swirl takes (16 MB).")) }
    return .read(limit: length, admission: Admission(client: client, isEncrypted: false))
  }

  public func handle(_ request: HTTPRequest, admission: Admission) async -> HTTPResponse {
    var response = HTTPResponse.json(await rpc(request.body))
    response.add("X-Transmission-Session-Id", sessionID)
    return response
  }

  enum SignIn {
    case right, wrong, busy
  }

  /// Whether the Authorization header has the interface's user and password.
  private func signIn(_ header: String?, client: String, now: Double) async -> SignIn {
    guard let header, header.utf8.count <= 2048, header.lowercased().hasPrefix("basic ") else { return .wrong }
    let mark = signInKey.mark(header)
    if let last = signIns[mark], now - last < 3600 {
      signIns[mark] = now
      return .right
    }
    guard let decoded = Data(base64Encoded: String(header.dropFirst(6)).trimmingCharacters(in: .whitespaces)),
      let text = String(data: decoded, encoding: .utf8), let colon = text.firstIndex(of: ":")
    else {
      waits.failed(client, now: now)
      return .wrong
    }
    let user = String(text[..<colon]), password = String(text[text.index(after: colon)...])
    guard let isRight = await Password.check(password, against: settings.passwordHash) else { return .busy }
    guard isRight, Password.equal(Array(user.utf8), Array(settings.user.utf8)) else {
      waits.failed(client, now: clock())
      return .wrong
    }
    waits.succeeded(client)
    if signIns.count >= 64, let oldest = signIns.min(by: { $0.value < $1.value })?.key { signIns[oldest] = nil }
    signIns[mark] = clock()
    return .right
  }

  static func page(_ status: Int, _ title: String, _ text: String) -> HTTPResponse {
    .text(status, "<h1>\(status): \(title)</h1><p>\(text)</p>", type: "text/html; charset=UTF-8")
  }

  static func retry(_ status: Int, after seconds: Double, _ text: String) -> HTTPResponse {
    var response = HTTPResponse.text(status, text)
    response.add("Retry-After", "\(Int(seconds.rounded(.up)))")
    return response
  }

  // MARK: RPC

  /// One request of the RPC: `{"result": "success", "arguments": {…}, "tag": …}`, or the reason instead of "success".
  func rpc(_ body: Data) async -> JSONValue {
    guard let request = try? JSONValue(parsing: body, depth: 16), case .object(let members) = request else {
      return ["result": "Swirl couldn’t read the request as JSON."]
    }
    let method = members["method"]?.stringValue ?? ""
    let arguments = members["arguments"]?.objectValue ?? [:]
    var answer: [String: JSONValue] = [:]
    if let tag = members["tag"], tag.intValue != nil { answer["tag"] = tag }
    do throws(Refusal) {
      answer["arguments"] = .object(try await call(method, arguments))
      answer["result"] = "success"
    } catch {
      answer["arguments"] = .object([:])
      answer["result"] = .string(error.message)
    }
    return .object(answer)
  }

  func call(_ method: String, _ a: [String: JSONValue]) async throws(Refusal) -> [String: JSONValue] {
    switch method {
    case "torrent-get": return try await torrentGet(a)
    case "torrent-add": return try await torrentAdd(a)
    case "torrent-start": try await each(a, "torrent.resume")
    case "torrent-start-now": try await each(a, "torrent.forceStart")
    case "torrent-stop": try await each(a, "torrent.pause")
    case "torrent-verify": try await each(a, "torrent.recheck")
    case "torrent-reannounce": try await each(a, "torrent.reannounce")
    case "torrent-remove":
      let ids = await chosen(a).map { JSONValue.string($0.id) }
      guard !ids.isEmpty else { return [:] }
      try await access.call("torrent.remove", ["ids": .array(ids), "deleteData": .bool(a["delete-local-data"]?.boolValue ?? false)])
    case "torrent-set": try await torrentSet(a)
    case "torrent-set-location":
      guard let location = a["location"]?.stringValue, !location.isEmpty else { throw Refusal(.invalid, "location is missing") }
      guard a["move"]?.boolValue == true else {
        throw Refusal(.invalid, "Swirl moves a transfer’s files itself: send move: true. It doesn’t look for them in another folder.")
      }
      let transfers = await chosen(a)
      guard !transfers.isEmpty else { return [:] }
      // One batch on the server, which goes on there after it was closed in the middle.
      try await access.call("torrent.move", ["ids": .array(transfers.map { .string($0.id) }), "folder": .string(location)])
    case "torrent-rename-path": return try await renamePath(a)
    case "queue-move-top", "queue-move-up", "queue-move-down", "queue-move-bottom":
      let all = await access.transfers()
      try await Common.move(await chosen(a, in: all), among: all, String(method.dropFirst("queue-move-".count)), access: access)
    case "session-get": return try await sessionGet(a)
    case "session-set": try await sessionSet(a)
    case "session-stats": return await sessionStats()
    case "free-space":
      guard let path = a["path"]?.stringValue, let folder = access.folder(path) else {
        throw Refusal(.forbiddenFolder, "Swirl only tells the free space of the folders it may download to.")
      }
      guard let space = access.engine.space(at: folder) else { throw Refusal(.failed, "The free space of that folder isn’t known.") }
      return ["path": .string(path), "size-bytes": .whole(space.free), "total_size": .whole(space.total)]
    case "port-test": return try await portTest(a)
    case "blocklist-update":
      try await access.call("blocklist.update")
      let statistics = await access.state("update")["statistics"]
      let size = (statistics?["blocklist"]?["ipv4Ranges"]?.intValue ?? 0) + (statistics?["blocklist"]?["ipv6Ranges"]?.intValue ?? 0)
      return ["blocklist-size": .whole(size)]
    case "session-close": throw Refusal(.forbidden, "Swirl Server keeps running: stop it on the server itself.")
    case "group-get": return ["group": []]
    case "group-set": throw Refusal(.invalid, "Swirl has no bandwidth groups: give each transfer its own limits.")
    default: throw Refusal(.invalid, "method name not recognized")
    }
    return [:]
  }

  // MARK: Transfers and their numbers

  /// Gives every transfer a number, and notes which are gone and which were active.
  private func refresh(_ transfers: [Transfer]) {
    let now = clock()
    var current = Set<String>()
    for transfer in transfers.sorted(by: { $0.addedDate < $1.addedDate }) {
      current.insert(transfer.id)
      if numbers[transfer.id] == nil { assign(transfer.id) }
      if transfer.isActive || transfer.downloadRate > 0 || transfer.uploadRate > 0 { lastActive[transfer.id] = now }
    }
    for id in listed.subtracting(current) {
      if let number = numbers[id] { removed.append((number, now)) }
      lastActive[id] = nil
      goals[id] = nil
    }
    removed.removeAll { now - $0.time > 60 }
    if removed.count > 1_000 { removed.removeFirst(removed.count - 1_000) }
    listed = current
  }

  @discardableResult
  private func assign(_ id: String) -> Int {
    if let number = numbers[id] { return number }
    let number = nextNumber
    nextNumber += 1
    numbers[id] = number
    byNumber[number] = id
    return number
  }

  /// The transfers that `ids` names: all of them without it, numbers, hashes, or "recently-active".
  private func chosen(_ a: [String: JSONValue], in given: [Transfer]? = nil) async -> [Transfer] {
    var all = given ?? []
    if given == nil { all = await access.transfers() }
    refresh(all)
    guard let ids = a["ids"] else { return all }
    if ids.stringValue == "recently-active" {
      let now = clock()
      return all.filter { now - (lastActive[$0.id] ?? 0) <= 60 || now - $0.addedDate <= 60 }
    }
    let items = ids.arrayValue ?? [ids]
    var result: [Transfer] = []
    for item in items.prefix(10_000) {
      let found: Transfer?
      if let number = item.intValue {
        found = byNumber[number].flatMap { id in all.first { $0.id == id } }
      } else if let text = item.stringValue {
        found = all.first { $0.isNamed(text) }
      } else {
        found = nil
      }
      if let found, !result.contains(where: { $0.id == found.id }) { result.append(found) }
    }
    return result
  }

  private func each(_ a: [String: JSONValue], _ method: String) async throws(Refusal) {
    let ids = await chosen(a).map { JSONValue.string($0.id) }
    guard !ids.isEmpty else { return }
    try await access.call(method, ["ids": .array(ids)])
  }

  // MARK: torrent-get

  /// The fields that need a transfer's details, which come one call each.
  static let detailFields: Set<String> = [
    "files", "fileStats", "priorities", "wanted", "peers", "peersFrom", "trackers", "trackerList", "trackerStats", "pieces", "pieceCount",
    "pieceSize", "comment", "creator", "dateCreated", "webseeds", "webseedsSendingToUs", "corruptEver", "availability", "file-count",
    "primary-mime-type", "haveValid", "haveUnchecked",
  ]

  func torrentGet(_ a: [String: JSONValue]) async throws(Refusal) -> [String: JSONValue] {
    guard let fields = a["fields"]?.arrayValue?.compactMap(\.stringValue), !fields.isEmpty else { throw Refusal(.invalid, "no fields given") }
    let transfers = await chosen(a)
    let settings = await Common.settings(access)
    let needsDetails = fields.contains(where: Self.detailFields.contains)
    let details = needsDetails ? await Common.details(transfers.map(\.id), access: access) : [:]
    let now = clock()
    let objects = transfers.map { transfer in
      fields.reduce(into: [String: JSONValue]()) { object, field in
        if let value = self.field(field, transfer, details[transfer.id], settings: settings, now: now) { object[field] = value }
      }
    }
    var result: [String: JSONValue] = [:]
    if a["format"]?.stringValue == "table" {
      let names = fields.filter { name in objects.first?[name] != nil || objects.isEmpty }
      let rows = objects.map { object -> JSONValue in .array(names.map { object[$0] ?? .null }) }
      result["torrents"] = .array([JSONValue.array(names.map(JSONValue.string))] + rows)
    } else {
      result["torrents"] = .array(objects.map(JSONValue.object))
    }
    if a["ids"]?.stringValue == "recently-active" { result["removed"] = .array(removed.map { .whole($0.number) }) }
    return result
  }

  /// Transmission's status: 0 stopped, 1 waiting to check, 2 checking, 3 waiting to download, 4 downloading, 5 waiting to seed,
  /// 6 seeding.
  static func status(_ transfer: Transfer) -> Int {
    switch transfer.activity {
    case "checking": transfer.isCheckWaiting ? 1 : 2
    case "fetchingMetadata", "downloading": 4
    case "seeding": 6
    case "queuedForDownload": 3
    case "queuedForSeeding": 5
    default: 0
    }
  }

  // The fields of rpc-spec.md's torrent-get, from the snapshot and, for some, the details.
  // swiftlint:disable:next cyclomatic_complexity function_body_length
  func field(_ name: String, _ t: Transfer, _ details: [String: JSONValue]?, settings: [String: JSONValue], now: Double) -> JSONValue? {
    let files = details.map(Common.files) ?? []
    switch name {
    case "id": return .whole(numbers[t.id] ?? 0)
    case "activityDate": return .whole(Int64(lastActive[t.id] ?? t.addedDate))
    case "addedDate": return .whole(Int64(t.addedDate))
    case "availability":
      guard let pieces = details?["pieces"]?["availability"]?.arrayValue else { return [] }
      return .array(pieces)
    case "bandwidthPriority": return .whole(t.priority < 2 ? -1 : t.priority > 2 ? 1 : 0)
    case "comment": return .string(details?["comment"]?.stringValue ?? "")
    case "corruptEver": return .whole(Int64(details?["wastedBytes"]?.doubleValue ?? 0))
    case "creator": return .string(details?["createdBy"]?.stringValue ?? "")
    case "dateCreated": return .whole(Int64(details?["creationDate"]?.doubleValue ?? 0))
    case "desiredAvailable": return .whole(t.left)
    case "doneDate": return .whole(Int64(t.completedDate ?? 0))
    case "downloadDir": return .string(t.savePath)
    case "downloadedEver": return .whole(t.downloadedTotal)
    case "downloadLimit": return .whole(Common.kibibytes(t.downloadLimit))
    case "downloadLimited": return .bool(t.downloadLimit != nil)
    case "editDate": return .whole(Int64(t.addedDate))
    case "error": return .whole(t.activity == "error" ? 3 : 0)
    case "errorString": return .string(t.activity == "error" ? t.errorMessage ?? "" : "")
    case "eta": return .whole(t.isComplete ? -1 : t.eta.map { Int64($0) } ?? -2)
    case "etaIdle": return .whole(-1)
    case "file-count": return .whole(files.count)
    case "files":
      return .array(
        files.map { file -> JSONValue in
          let length = Int64(file["length"]?.doubleValue ?? 0)
          return [
            "bytesCompleted": .whole(Int64(Double(length) * (file["progress"]?.doubleValue ?? 0))), "length": .whole(length),
            "name": .string(Common.fileName(file, transfer: t, count: files.count)),
          ]
        })
    case "fileStats":
      return .array(
        files.map { file -> JSONValue in
          let length = Int64(file["length"]?.doubleValue ?? 0)
          let priority = file["priority"]?.intValue ?? 4
          return [
            "bytesCompleted": .whole(Int64(Double(length) * (file["progress"]?.doubleValue ?? 0))), "wanted": .bool(priority != 0),
            "priority": .whole(Self.filePriority(priority)),
          ]
        })
    case "group": return ""
    case "hashString": return .string(t.hash)
    case "haveUnchecked": return 0
    case "haveValid": return .whole(t.completedSize)
    case "honorsSessionLimits": return true
    case "isFinished": return .bool(t.isComplete && t.ratioLimit.map { t.ratio >= $0 } == true && t.isPaused)
    case "isPrivate": return .bool(t.isPrivate)
    case "isStalled": return .bool(t.isStalled)
    case "labels": return .array(t.labels.map(JSONValue.string))
    case "leftUntilDone": return .whole(t.left)
    case "magnetLink": return .string(t.magnetURI)
    case "manualAnnounceTime": return .whole(-1)
    case "maxConnectedPeers", "peer-limit": return .whole(settings["maxConnectionsPerTorrent"]?.intValue ?? 50)
    case "metadataPercentComplete": return .whole(t.hasMetadata ? 1 : 0)
    case "name": return .string(t.name)
    case "peers":
      return .array(
        (details?["peers"]?.arrayValue ?? []).compactMap(\.objectValue).map { peer -> JSONValue in
          let address = peer["address"]?.stringValue ?? ""
          let host = Gate.host(ofNode: address)
          let port = address.split(separator: ":").last.flatMap { Int($0) } ?? 0
          return [
            "address": .string(host), "port": .whole(port), "clientName": .string(peer["client"]?.stringValue ?? ""),
            "clientIsChoked": false, "clientIsInterested": .bool((peer["downloadRate"]?.doubleValue ?? 0) > 0),
            "flagStr": .string(peer["flags"]?.stringValue ?? ""), "isDownloadingFrom": .bool((peer["downloadRate"]?.doubleValue ?? 0) > 0),
            "isEncrypted": .bool(peer["isEncrypted"]?.boolValue ?? false), "isIncoming": .bool(peer["isIncoming"]?.boolValue ?? false),
            "isUploadingTo": .bool((peer["uploadRate"]?.doubleValue ?? 0) > 0), "isUTP": .bool(peer["isUTP"]?.boolValue ?? false),
            "peerIsChoked": false, "peerIsInterested": .bool((peer["uploadRate"]?.doubleValue ?? 0) > 0),
            "progress": JSONValue(peer["progress"]?.doubleValue ?? 0), "rateToClient": .whole(Int64(peer["downloadRate"]?.doubleValue ?? 0)),
            "rateToPeer": .whole(Int64(peer["uploadRate"]?.doubleValue ?? 0)),
          ]
        })
    case "peersConnected": return .whole(t.connectedSeeds + t.connectedPeers)
    case "peersFrom":
      var counts: [String: Int] = ["fromCache": 0, "fromDht": 0, "fromIncoming": 0, "fromLpd": 0, "fromLtep": 0, "fromPex": 0, "fromTracker": 0]
      for peer in (details?["peers"]?.arrayValue ?? []) {
        let key: String =
          switch peer["source"]?.stringValue {
          case "dht": "fromDht"
          case "incoming": "fromIncoming"
          case "lpd": "fromLpd"
          case "pex": "fromPex"
          case "tracker": "fromTracker"
          default: "fromCache"
          }
        counts[key, default: 0] += 1
      }
      return .object(counts.mapValues { JSONValue.whole($0) })
    case "peersGettingFromUs":
      if let peers = details?["peers"]?.arrayValue { return .whole(peers.filter { ($0["uploadRate"]?.doubleValue ?? 0) > 0 }.count) }
      return .whole(t.uploadRate > 0 ? max(t.connectedPeers, 1) : 0)
    case "peersSendingToUs":
      if let peers = details?["peers"]?.arrayValue { return .whole(peers.filter { ($0["downloadRate"]?.doubleValue ?? 0) > 0 }.count) }
      return .whole(t.downloadRate > 0 ? max(t.connectedSeeds, 1) : 0)
    case "percentComplete": return JSONValue(t.totalSize > 0 ? Double(t.completedSize) / Double(t.totalSize) : 0)
    case "percentDone": return JSONValue(t.progress)
    case "pieces": return .string(details?["pieces"]?["have"]?.stringValue ?? "")
    case "pieceCount": return .whole(details?["pieces"]?["pieceCount"]?.intValue ?? 0)
    case "pieceSize": return .whole(details?["pieceLength"]?.intValue ?? details?["pieces"]?["pieceLength"]?.intValue ?? 0)
    case "priorities": return .array(files.map { .whole(Self.filePriority($0["priority"]?.intValue ?? 4)) })
    case "primary-mime-type": return .string(Common.mimeType(files))
    case "queuePosition": return .whole(t.queuePosition)
    case "rateDownload": return .whole(t.downloadRate)
    case "rateUpload": return .whole(t.uploadRate)
    case "recheckProgress": return JSONValue(t.activity == "checking" ? t.checkProgress ?? 0 : 0)
    case "secondsDownloading": return .whole(Int64(max((t.completedDate ?? now) - t.addedDate, 0)))
    case "secondsSeeding": return .whole(Int64(t.completedDate.map { max(now - $0, 0) } ?? 0))
    case "seedIdleLimit": return 30
    case "seedIdleMode": return 0
    case "seedRatioLimit": return JSONValue(t.ratioLimit ?? settings["ratioLimit"]?.doubleValue ?? 2)
    case "seedRatioMode": return .whole(t.ratioLimit != nil ? 1 : 0)
    case "sequentialDownload": return .bool(t.isSequential)
    case "sizeWhenDone": return .whole(t.wantedSize)
    case "startDate": return .whole(Int64(t.addedDate))
    case "status": return .whole(Self.status(t))
    case "torrentFile": return ""
    case "totalSize": return .whole(t.totalSize)
    case "trackers", "trackerStats":
      return .array(
        Common.trackers(details ?? [:]).enumerated().map { (index, tracker) -> JSONValue in
          let url = tracker["url"]?.stringValue ?? ""
          var object: [String: JSONValue] = [
            "announce": .string(url), "id": .whole(index), "scrape": .string(Self.scrape(url)), "sitename": .string(Self.site(url)),
            "tier": .whole(tracker["tier"]?.intValue ?? 0),
          ]
          guard name == "trackerStats" else { return .object(object) }
          let state = tracker["state"]?.stringValue ?? "notContacted"
          object["host"] = .string(URLComponents(string: url)?.host ?? "")
          object["announceState"] = .whole(state == "updating" ? 3 : state == "disabled" ? 0 : 1)
          object["downloadCount"] = .whole(tracker["downloaded"]?.intValue ?? -1)
          object["hasAnnounced"] = .bool(tracker["lastAnnounce"] != nil)
          object["hasScraped"] = .bool(tracker["countedAt"] != nil)
          object["isBackup"] = false
          object["lastAnnouncePeerCount"] = .whole(tracker["peersReceived"]?.intValue ?? 0)
          object["lastAnnounceResult"] = .string(tracker["message"]?.stringValue ?? (state == "working" ? "Success" : ""))
          object["lastAnnounceStartTime"] = .whole(Int64(tracker["lastAnnounce"]?.doubleValue ?? 0))
          object["lastAnnounceSucceeded"] = .bool(state == "working")
          object["lastAnnounceTime"] = .whole(Int64(tracker["lastAnnounce"]?.doubleValue ?? 0))
          object["lastAnnounceTimedOut"] = false
          object["lastScrapeResult"] = ""
          object["lastScrapeStartTime"] = .whole(Int64(tracker["countedAt"]?.doubleValue ?? 0))
          object["lastScrapeSucceeded"] = .bool(tracker["countedAt"] != nil)
          object["lastScrapeTime"] = .whole(Int64(tracker["countedAt"]?.doubleValue ?? 0))
          object["lastScrapeTimedOut"] = false
          object["leecherCount"] = .whole(tracker["leechers"]?.intValue ?? -1)
          object["nextAnnounceTime"] = .whole(Int64(tracker["nextAnnounce"]?.doubleValue ?? 0))
          object["nextScrapeTime"] = 0
          object["scrapeState"] = 1
          object["seederCount"] = .whole(tracker["seeders"]?.intValue ?? -1)
          return .object(object)
        })
    case "trackerList":
      let trackers = Common.trackers(details ?? [:])
      var lines: [String] = []
      var tier: Int?
      for tracker in trackers {
        let current = tracker["tier"]?.intValue ?? 0
        if let tier, tier != current { lines.append("") }
        tier = current
        lines.append(tracker["url"]?.stringValue ?? "")
      }
      return .string(lines.joined(separator: "\n"))
    case "uploadedEver": return .whole(t.uploadedTotal)
    case "uploadLimit": return .whole(Common.kibibytes(t.uploadLimit))
    case "uploadLimited": return .bool(t.uploadLimit != nil)
    case "uploadRatio": return JSONValue(t.downloadedTotal > 0 || t.uploadedTotal > 0 ? t.ratio : -1)
    case "wanted": return .array(files.map { .bool(($0["priority"]?.intValue ?? 4) != 0) })
    case "webseeds": return .array((details?["webSeeds"]?.arrayValue ?? []).compactMap { $0["url"] })
    case "webseedsSendingToUs":
      return .whole((details?["webSeeds"]?.arrayValue ?? []).filter { ($0["downloadRate"]?.doubleValue ?? 0) > 0 }.count)
    default: return nil
    }
  }

  /// Transmission's file priorities: -1 low, 0 normal, 1 high. Swirl's are 1 low, 4 normal, 6 high, 7 highest, 0 skipped.
  static func filePriority(_ swirl: Int) -> Int { swirl == 1 ? -1 : swirl >= 6 ? 1 : 0 }

  /// A tracker's scrape address, by BEP 48's rule for announce addresses.
  static func scrape(_ announce: String) -> String {
    guard let slash = announce.lastIndex(of: "/"), announce[slash...].hasPrefix("/announce") else { return "" }
    return String(announce[..<slash]) + "/scrape" + announce[announce.index(slash, offsetBy: "/announce".count)...]
  }

  /// "tracker.example.org" as "example".
  static func site(_ announce: String) -> String {
    guard let host = URLComponents(string: announce)?.host else { return "" }
    let parts = host.split(separator: ".")
    return parts.count >= 2 ? String(parts[parts.count - 2]) : host
  }

  // MARK: torrent-add

  func torrentAdd(_ a: [String: JSONValue]) async throws(Refusal) -> [String: JSONValue] {
    var options: [String: JSONValue] = [:]
    if let folder = a["download-dir"]?.stringValue, !folder.isEmpty {
      options["save"] = ["folder": .string(folder)]
      options["placeIsChosen"] = true
    }
    if let paused = a["paused"]?.boolValue { options["paused"] = .bool(paused) }
    if let labels = a["labels"]?.arrayValue { options["labels"] = .array(labels.compactMap { $0.stringValue.map(JSONValue.string) }) }
    if let priority = a["bandwidthPriority"]?.intValue { options["priority"] = .whole(priority < 0 ? 1 : priority > 0 ? 4 : 2) }
    if a["sequentialDownload"]?.boolValue == true { options["sequential"] = true }

    if let metainfo = a["metainfo"]?.stringValue {
      let inspected = try await access.call("torrent.inspect", ["base64": .string(metainfo.filter { !$0.isWhitespace })])
      guard let token = inspected["token"]?.stringValue else { throw Refusal(.invalid, "invalid or corrupt torrent file") }
      let name = inspected["name"]?.stringValue ?? ""
      var priorities: [String: JSONValue] = [:]
      for (key, value) in [("priority-low", 1), ("priority-normal", 4), ("priority-high", 6), ("files-unwanted", 0)] {
        for index in a[key]?.arrayValue ?? [] { if let index = index.intValue { priorities[String(index)] = .whole(value) } }
      }
      if !priorities.isEmpty { options["filePriorities"] = .object(priorities) }
      options["token"] = .string(token)
      do throws(Refusal) {
        let added = try await access.call("torrent.add", options)
        return ["torrent-added": answer(added["id"]?.stringValue ?? "", name: name, hash: inspected["infoHash"]?.stringValue)]
      } catch let error where error.kind == .duplicate {
        return try await duplicate(inspected["infoHash"]?.stringValue, name: name)
      }
    }
    guard let filename = a["filename"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !filename.isEmpty else {
      throw Refusal(.invalid, "no filename or metainfo specified")
    }
    if filename.lowercased().hasPrefix("magnet:") {
      options["uri"] = .string(filename)
      let name = Common.magnetName(filename) ?? ""
      do throws(Refusal) {
        let added = try await access.call("torrent.addMagnet", options)
        let id = added["id"]?.stringValue ?? ""
        return ["torrent-added": answer(id, name: name, hash: id)]
      } catch let error where error.kind == .duplicate {
        return try await duplicate(Self.magnetHash(filename), name: name)
      }
    }
    let lower = filename.lowercased()
    guard lower.hasPrefix("http://") || lower.hasPrefix("https://") else {
      throw Refusal(.invalid, "Swirl takes torrent files as metainfo, magnet links or web addresses here, never a path on the server.")
    }
    // The engine fetches it, along its own route, and adds what it finds there.
    options["url"] = .string(filename)
    options["as"] = "torrent"
    if let cookies = a["cookies"]?.stringValue, !cookies.isEmpty { options["cookies"] = .string(cookies) }
    try await access.call("web.open", options)
    return [:]
  }

  private func answer(_ id: String, name: String, hash: String?) -> JSONValue {
    let number = assign(id)
    let shownHash = (hash.map { $0.count == 64 ? String($0.prefix(40)) : $0 } ?? id).lowercased()
    return ["id": .whole(number), "name": .string(name), "hashString": .string(shownHash)]
  }

  private func duplicate(_ hash: String?, name: String) async throws(Refusal) -> [String: JSONValue] {
    let transfers = await access.transfers()
    refresh(transfers)
    guard let hash, let existing = transfers.first(where: { $0.isNamed(hash) || $0.isNamed(String(hash.prefix(40))) }) else {
      throw Refusal(.duplicate, "duplicate torrent")
    }
    return ["torrent-duplicate": ["id": .whole(assign(existing.id)), "name": .string(existing.name), "hashString": .string(existing.hash)]]
  }

  /// The info hash of a magnet link, in hexadecimal: v1 (`btih`, also as base32) or v2 (`btmh`).
  static func magnetHash(_ link: String) -> String? {
    guard let items = URLComponents(string: link)?.queryItems else { return nil }
    for item in items where item.name == "xt" {
      guard let value = item.value?.lowercased() else { continue }
      if value.hasPrefix("urn:btih:") {
        let hash = String(value.dropFirst(9))
        if hash.count == 40 { return hash }
        if hash.count == 32, let bytes = base32(hash) { return bytes.map { String(format: "%02x", $0) }.joined() }
      } else if value.hasPrefix("urn:btmh:1220") {
        return String(value.dropFirst(13))
      }
    }
    return nil
  }

  static func base32(_ text: String) -> [UInt8]? {
    let alphabet = Array("abcdefghijklmnopqrstuvwxyz234567")
    var bits = 0, value = 0
    var bytes: [UInt8] = []
    for character in text {
      guard let index = alphabet.firstIndex(of: character) else { return nil }
      value = value << 5 | index
      bits += 5
      if bits >= 8 {
        bytes.append(UInt8((value >> (bits - 8)) & 0xFF))
        bits -= 8
      }
    }
    return bytes.count == 20 ? bytes : nil
  }

  // MARK: torrent-set

  func torrentSet(_ a: [String: JSONValue]) async throws(Refusal) {
    let transfers = await chosen(a)
    guard !transfers.isEmpty else { return }
    let ids = JSONValue.array(transfers.map { .string($0.id) })
    if let priority = a["bandwidthPriority"]?.intValue {
      try await access.call("torrent.setPriority", ["ids": ids, "priority": .whole(priority < 0 ? 1 : priority > 0 ? 4 : 2)])
    }
    if let labels = a["labels"]?.arrayValue {
      try await access.call("torrent.setLabels", ["ids": ids, "labels": .array(labels.compactMap { $0.stringValue.map(JSONValue.string) })])
    }
    if let on = a["sequentialDownload"]?.boolValue { try await access.call("torrent.setSequential", ["ids": ids, "on": .bool(on)]) }
    if let position = a["queuePosition"]?.intValue { try await access.call("torrent.moveInQueue", ["ids": ids, "to": .whole(max(position, 0))]) }
    if let location = a["location"]?.stringValue, !location.isEmpty {
      // One batch on the server, which goes on there after it was closed in the middle.
      try await access.call("torrent.move", ["ids": ids, "folder": .string(location)])
    }
    let limitKeys = ["downloadLimit", "downloadLimited", "uploadLimit", "uploadLimited"]
    let goalKeys = ["seedRatioLimit", "seedRatioMode"]
    let fileKeys = ["files-wanted", "files-unwanted", "priority-high", "priority-low", "priority-normal"]
    let trackerKeys = ["trackerAdd", "trackerRemove", "trackerReplace", "trackerList"]
    for transfer in transfers {
      let id = JSONValue.string(transfer.id)
      if limitKeys.contains(where: { a[$0] != nil }) {
        func limit(_ key: String, _ current: Int64?) -> JSONValue {
          let isLimited = a[key + "ed"]?.boolValue ?? (current != nil)
          guard isLimited else { return .null }
          if let given = a[key]?.intValue { return .whole(min(Int64(max(given, 0)), EngineAccess.fastestLimit) * 1024) }
          return .whole(current ?? 100 * 1024)
        }
        try await access.call("torrent.setLimits", ["id": id, "download": limit("downloadLimit", transfer.downloadLimit), "upload": limit("uploadLimit", transfer.uploadLimit)])
      }
      if goalKeys.contains(where: { a[$0] != nil }) {
        let mode = a["seedRatioMode"]?.intValue ?? (transfer.ratioLimit != nil ? 1 : 0)
        let ratio: Double? = mode == 1 ? a["seedRatioLimit"]?.doubleValue ?? transfer.ratioLimit ?? 2 : nil
        let minutes = goals[transfer.id]?.minutes
        goals[transfer.id] = (ratio, minutes)
        try await access.call(
          "torrent.setSeedingGoals", ["id": id, "ratio": ratio.map { JSONValue($0) } ?? .null, "minutes": minutes.map { JSONValue.whole($0) } ?? .null])
      }
      guard fileKeys.contains(where: { a[$0] != nil }) || trackerKeys.contains(where: { a[$0] != nil }) else { continue }
      let details = try await access.call("torrent.details", ["id": id])
      if fileKeys.contains(where: { a[$0] != nil }) {
        var priorities: [String: JSONValue] = [:]
        let current = Dictionary(Common.files(details.objectValue ?? [:]).map { ($0["index"]?.intValue ?? -1, $0["priority"]?.intValue ?? 4) }) { first, _ in first }
        let all = a.keys.contains { $0.hasPrefix("priority-") || $0.hasPrefix("files-") }
        func indexes(_ key: String) -> [Int] {
          guard let value = a[key] else { return [] }
          // An empty list means every file.
          let list = value.arrayValue?.compactMap(\.intValue) ?? []
          return list.isEmpty && all ? Array(current.keys).filter { $0 >= 0 } : list
        }
        for index in indexes("files-wanted") where current[index] == 0 { priorities[String(index)] = 4 }
        for (key, value) in [("priority-low", 1), ("priority-normal", 4), ("priority-high", 6)] {
          for index in indexes(key) where current[index] != 0 || priorities[String(index)] != nil { priorities[String(index)] = .whole(value) }
        }
        for index in indexes("files-unwanted") { priorities[String(index)] = 0 }
        if !priorities.isEmpty { try await access.call("torrent.setFilePriorities", ["id": id, "priorities": .object(priorities)]) }
      }
      if trackerKeys.contains(where: { a[$0] != nil }) {
        let urls = Common.trackers(details.objectValue ?? [:]).compactMap { $0["url"]?.stringValue }
        for url in a["trackerAdd"]?.arrayValue?.compactMap(\.stringValue) ?? [] where !urls.contains(url) {
          try await access.call("torrent.addTracker", ["id": id, "url": .string(url)])
        }
        for number in a["trackerRemove"]?.arrayValue?.compactMap(\.intValue) ?? [] where urls.indices.contains(number) {
          try await access.call("torrent.removeTracker", ["id": id, "url": .string(urls[number])])
        }
        let pairs = a["trackerReplace"]?.arrayValue ?? []
        for pair in stride(from: 0, to: pairs.count - 1, by: 2) {
          guard let number = pairs[pair].intValue, urls.indices.contains(number), let url = pairs[pair + 1].stringValue else { continue }
          try await access.call("trackers.replace", ["old": .string(urls[number]), "new": .string(url), "ids": [id]])
        }
        if let list = a["trackerList"]?.stringValue {
          let wanted = list.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
          for url in wanted where !urls.contains(url) { try await access.call("torrent.addTracker", ["id": id, "url": .string(url)]) }
          for url in urls where !wanted.contains(url) { try await access.call("torrent.removeTracker", ["id": id, "url": .string(url)]) }
        }
      }
    }
  }

  // MARK: torrent-rename-path

  func renamePath(_ a: [String: JSONValue]) async throws(Refusal) -> [String: JSONValue] {
    let transfers = await chosen(a)
    guard transfers.count == 1, let transfer = transfers.first else { throw Refusal(.invalid, "torrent-rename-path requires 1 torrent") }
    guard let path = a["path"]?.stringValue, let name = a["name"]?.stringValue, !name.isEmpty, !name.contains("/"), name != ".", name != ".." else {
      throw Refusal(.invalid, "Invalid argument")
    }
    let id = JSONValue.string(transfer.id)
    if path == transfer.name {
      try await access.call("torrent.rename", ["id": id, "name": .string(name)])
    } else {
      let files = Common.files(try await access.call("torrent.details", ["id": id]).objectValue ?? [:])
      guard let file = files.first(where: { Common.fileName($0, transfer: transfer, count: files.count) == path }), let index = file["index"]?.intValue else {
        throw Refusal(.invalid, "Swirl renames the torrent itself or one of its files, not a folder inside it.")
      }
      try await access.call("torrent.renameFile", ["id": id, "index": .whole(index), "name": .string(name)])
    }
    return ["path": .string(path), "name": .string(name), "id": .whole(numbers[transfer.id] ?? 0)]
  }

  // MARK: Session

  /// Transmission's session as Swirl's settings have it. Speeds are in KiB/s, as `units` says.
  func session(_ settings: [String: JSONValue], statistics: [String: JSONValue]) -> [String: JSONValue] {
    func flag(_ key: String) -> JSONValue { .bool(settings[key]?.boolValue ?? false) }
    func whole(_ key: String, _ usual: Int = 0) -> JSONValue { .whole(settings[key]?.intValue ?? usual) }
    let encryption: String =
      switch settings["encryption"]?.stringValue {
      case "require": "required"
      case "disabled": "tolerated"
      default: "preferred"
      }
    let days = (settings["scheduleDays"]?.arrayValue ?? []).compactMap(\.intValue).reduce(0) { $0 | ((1...7).contains($1) ? 1 << ($1 - 1) : 0) }
    let lists = (settings["blocklists"]?["lists"]?.arrayValue ?? []).compactMap(\.objectValue)
    let blocklist = statistics["blocklist"]
    let downloads = settings["downloadFolderPath"]?.stringValue ?? access.engine.folders.first ?? ""
    let unfinished = settings["disk"]?["unfinishedFolder"]?.stringValue
    let trackers = settings["trackers"]
    let maxDownloads = settings["maxActiveDownloads"]?.intValue ?? 0
    let maxSeeds = settings["maxActiveSeeds"]?.intValue ?? 0
    var result: [String: JSONValue] = [
      "alt-speed-down": whole("alternativeDownloadLimit"), "alt-speed-enabled": flag("alternativeSpeedsEnabled"),
      "alt-speed-time-begin": whole("scheduleStart", 540), "alt-speed-time-day": .whole(days == 0 ? 127 : days),
      "alt-speed-time-enabled": flag("scheduleEnabled"), "alt-speed-time-end": whole("scheduleEnd", 1020), "alt-speed-up": whole("alternativeUploadLimit"),
    ]
    result["blocklist-enabled"] = .bool(lists.contains { $0["isEnabled"]?.boolValue == true })
    result["blocklist-size"] = .whole((blocklist?["ipv4Ranges"]?.intValue ?? 0) + (blocklist?["ipv6Ranges"]?.intValue ?? 0))
    result["blocklist-url"] = .string(lists.first?["url"]?.stringValue ?? "")
    result["cache-size-mb"] = 4
    result["config-dir"] = ""
    let extra = (trackers?["extraTrackers"]?.arrayValue ?? []).compactMap(\.stringValue).joined(separator: "\n")
    result["default-trackers"] = .string(trackers?["addsExtraTrackers"]?.boolValue == true ? extra : "")
    result["dht-enabled"] = flag("dhtEnabled")
    result["download-dir"] = .string(downloads)
    result["download-dir-free-space"] = .whole(access.engine.space(at: downloads)?.free ?? -1)
    result["download-queue-enabled"] = .bool(maxDownloads > 0)
    result["download-queue-size"] = .whole(maxDownloads)
    result["encryption"] = .string(encryption)
    result["idle-seeding-limit"] = 30
    result["idle-seeding-limit-enabled"] = false
    result["incomplete-dir"] = .string(unfinished ?? "")
    result["incomplete-dir-enabled"] = .bool(unfinished != nil)
    result["lpd-enabled"] = flag("lpdEnabled")
    result["peer-limit-global"] = whole("maxConnections", 200)
    result["peer-limit-per-torrent"] = whole("maxConnectionsPerTorrent", 50)
    result["peer-port"] = whole("listenPort", 51413)
    result["peer-port-random-on-start"] = flag("randomizePort")
    result["pex-enabled"] = flag("pexEnabled")
    result["port-forwarding-enabled"] = flag("portMapping")
    result["queue-stalled-enabled"] = .bool(settings["queue"]?["slow"]?["isEnabled"]?.boolValue ?? false)
    result["queue-stalled-minutes"] = .whole(max((settings["queue"]?["slow"]?["patience"]?.intValue ?? 1800) / 60, 1))
    result["rename-partial-files"] = .bool(settings["disk"]?["partEnding"] != nil)
    result["rpc-version"] = 17
    result["rpc-version-minimum"] = 14
    result["rpc-version-semver"] = "5.3.0"
    for name in ["script-torrent-added", "script-torrent-done", "script-torrent-done-seeding"] {
      result[name + "-enabled"] = false
      result[name + "-filename"] = ""
    }
    result["seed-queue-enabled"] = .bool(maxSeeds > 0)
    result["seed-queue-size"] = .whole(maxSeeds)
    result["seedRatioLimit"] = JSONValue(settings["ratioLimit"]?.doubleValue ?? 2)
    result["seedRatioLimited"] = flag("ratioLimitEnabled")
    result["session-id"] = .string(sessionID)
    result["speed-limit-down"] = whole("downloadLimit")
    result["speed-limit-down-enabled"] = flag("downloadLimitEnabled")
    result["speed-limit-up"] = whole("uploadLimit")
    result["speed-limit-up-enabled"] = flag("uploadLimitEnabled")
    result["start-added-torrents"] = true
    result["trash-original-torrent-files"] = false
    let units: JSONValue = ["KiB/s", "MiB/s", "GiB/s", "TiB/s"]
    let sizes: JSONValue = ["KiB", "MiB", "GiB", "TiB"]
    result["units"] = ["speed-units": units, "speed-bytes": 1024, "size-units": sizes, "size-bytes": 1024, "memory-units": sizes, "memory-bytes": 1024]
    result["utp-enabled"] = .bool(settings["peerTransport"]?.stringValue != "onlyTCP")
    result["version"] = "4.0.6 (Swirl)"
    return result
  }

  func sessionGet(_ a: [String: JSONValue]) async throws(Refusal) -> [String: JSONValue] {
    let all = session(await Common.settings(access), statistics: await access.state("update")["statistics"]?.objectValue ?? [:])
    guard let fields = a["fields"]?.arrayValue?.compactMap(\.stringValue), !fields.isEmpty else { return all }
    return all.filter { fields.contains($0.key) }
  }

  /// Transmission's names of the settings that programs may change, the speed limits, with Swirl's.
  static let speedNames: [String: String] = [
    "alt-speed-down": "alternativeDownloadLimit", "alt-speed-up": "alternativeUploadLimit", "alt-speed-enabled": "alternativeSpeedsEnabled",
    "speed-limit-down": "downloadLimit", "speed-limit-down-enabled": "downloadLimitEnabled", "speed-limit-up": "uploadLimit",
    "speed-limit-up-enabled": "uploadLimitEnabled",
  ]

  /// Changes the speed limits. Any other setting that would change is refused: that's managing the server, which programs
  /// never may; one that stays as it is, as programs send back what they read, is fine.
  func sessionSet(_ a: [String: JSONValue]) async throws(Refusal) {
    let current = session(await Common.settings(access), statistics: [:])
    var changes: [String: JSONValue] = [:]
    for (key, value) in a {
      if let name = Self.speedNames[key] {
        if let flag = value.boolValue {
          changes[name] = .bool(flag)
        } else if let number = value.intValue {
          changes[name] = .whole(max(number, 0))
        }
        continue
      }
      guard let now = current[key], key != "session-id", key != "units", now != value else { continue }
      // Numbers may come as 1.0 where they are 1.
      if let old = now.doubleValue, let new = value.doubleValue, old == new { continue }
      throw Refusal(.forbidden, "Programs may only change Swirl’s speed limits: \(key) is for Swirl’s apps.")
    }
    if !changes.isEmpty { try await access.call("settings.set", changes) }
  }

  func sessionStats() async -> [String: JSONValue] {
    let transfers = await access.transfers()
    let statistics = await access.state("update")["statistics"]?.objectValue ?? [:]
    let seconds = Int64(clock() - started)
    func bytes(_ key: String) -> JSONValue { .whole(Int64(statistics[key]?.doubleValue ?? 0)) }
    return [
      "activeTorrentCount": .whole(transfers.filter(\.isActive).count), "downloadSpeed": bytes("downloadRate"),
      "pausedTorrentCount": .whole(transfers.filter(\.isPaused).count), "torrentCount": .whole(transfers.count), "uploadSpeed": bytes("uploadRate"),
      "cumulative-stats": [
        "downloadedBytes": bytes("allTimeDownloaded"), "uploadedBytes": bytes("allTimeUploaded"), "filesAdded": .whole(transfers.count), "sessionCount": 1,
        "secondsActive": .whole(seconds),
      ],
      "current-stats": [
        "downloadedBytes": bytes("sessionDownloaded"), "uploadedBytes": bytes("sessionUploaded"), "filesAdded": 0, "sessionCount": 1,
        "secondsActive": .whole(seconds),
      ],
    ]
  }

  /// Whether peers can reach this server, from Swirl's connection check: a new check when one may run now, otherwise the last
  /// one's result. Nothing is made up when neither is there.
  func portTest(_ a: [String: JSONValue]) async throws(Refusal) -> [String: JSONValue] {
    let family = a["ip_protocol"]?.stringValue
    func results() async -> (check: [String: JSONValue], finished: Double?) {
      let check = await access.state("update")["statistics"]?["reachability"]?["check"]?.objectValue ?? [:]
      return (check, check["finishedAt"]?.doubleValue)
    }
    var (check, finished) = await results()
    // A new check is changing something, which only a program with control may start; the others get the last one's result.
    if access.allows(.control), check["isAvailable"]?.boolValue == true, check["canRun"]?.boolValue == true {
      try await access.call("reachability.check")
      for _ in 0..<60 {
        try? await Task.sleep(for: .milliseconds(500))
        let latest = await results()
        if latest.finished != finished, latest.check["isRunning"]?.boolValue != true {
          (check, finished) = latest
          break
        }
      }
    }
    let found = (check["results"]?.arrayValue ?? []).compactMap(\.objectValue).filter { family == nil || $0["family"]?.stringValue == family }
    guard !found.isEmpty else {
      throw Refusal(.failed, check["unavailableReason"]?.stringValue ?? check["problem"]?.stringValue ?? "Swirl couldn’t test the port now.")
    }
    var result: [String: JSONValue] = ["port-is-open": .bool(found.contains { $0["tcp"]?.stringValue == "reached" || $0["utp"]?.stringValue == "reached" })]
    if let family { result["ip_protocol"] = .string(family) }
    return result
  }
}
