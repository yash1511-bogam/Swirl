import Foundation
import Synchronization

/// A WebDAV server (RFC 4918): Nextcloud, ownCloud, and most NAS devices, such as Synology's and QNAP's, and Apache's or
/// nginx's WebDAV.
///
/// - Nextcloud and ownCloud are recognized by their address. Files then go in parts that can be continued after an
///   interruption (their chunked upload, version 2), and Nextcloud works out the checksum of each part and of the whole file
///   as it arrives (`X-Hash`).
/// - Other servers get a file in one request while it's made (`WebDAVStreamWriter`). That can't be continued: an interrupted
///   file starts again. It's called "….part" until it's complete.
/// - Nothing is ever replaced: a file is only made where nothing is (`If-None-Match: *`), and a name is only given where
///   nothing has it (`Overwrite: F`).
/// - The name and password go as Basic over TLS, or as Digest where the server asks for that (`WebDAVSignIn`). Plain http is
///   only taken for addresses in the person's own network. A certificate that no authority signed, as a NAS has, is only
///   taken once the person said yes to its fingerprint (`ServerTrust`).
final class WebDAVDrive: CloudDrive {
  /// What the server turned out to be, once it was asked.
  struct Layout: Sendable {
    /// The connection's top folder, ending with "/".
    var root: URL
    var cloud: Cloud?

    /// Nextcloud or ownCloud.
    struct Cloud: Sendable {
      /// Where it's installed, ending with "/", such as "https://example.com/nextcloud/".
      var base: URL
      /// The user's identifier in its paths, which can be another than the name used to sign in.
      var user: String
      var isNextcloud: Bool
      /// The top folder, from the user's own, such as "" or "Swirl".
      var folder: String
      /// Where uploads in parts are put together, ending with "/", if the server offers that.
      var uploads: URL?
      /// The largest part it takes, and how many at once, where it says.
      var largestPart: Int64?
      var atOnce: Int?
      /// What's deleted goes to its bin first.
      var hasTrash = false
      /// The most days a public link may last, where the server makes every one of them end.
      var mostLinkDays: Int?
    }

    /// The address of a path from the top folder. Folders end with "/".
    func url(_ path: String, isFolder: Bool = false) -> URL { Self.url(root, path, isFolder: isFolder) }

    static func url(_ base: URL, _ path: String, isFolder: Bool) -> URL {
      let escaped = path.split(separator: "/").map { CloudPath.escape(String($0), keepingSlashes: false) }.joined(separator: "/")
      guard !escaped.isEmpty else { return base }
      return URL(string: base.absoluteString + escaped + (isFolder ? "/" : "")) ?? base
    }
  }

  /// The connection, whose unfinished uploads Swirl notes.
  let owner: UUID
  /// Where it is, or what's wrong with what was entered.
  let address: Result<WebDAVAddress, CloudError>
  let signIn: WebDAVSignIn
  let trust: ServerTrust
  private let discovery = Discovery()
  /// What's known of the server, for what has to be said without asking it.
  private let known = Mutex<Layout?>(nil)
  /// Several parts go to Nextcloud and ownCloud at once, as many as they say they take.
  let pace: PartPace
  /// The size of the parts of large files. Nextcloud takes 5 MB to 5 GB, except for the last one.
  private let partSize: Int64

  /// The most parts of one file, and the least size of a part, as Nextcloud wants them.
  static let mostParts = 10_000
  static let leastPart: Int64 = 5 * 1_048_576
  /// What WebDAV's questions about properties are written in.
  static let xml = "application/xml; charset=utf-8"

  init(_ account: CloudAccount, partSize: Int64 = 10 * 1_048_576) {
    owner = account.id
    let text = account[.host]
    let parsed = Result { try WebDAVAddress(text) }.mapError { $0 as? CloudError ?? .hostNotFound(text) }
    address = parsed
    signIn = WebDAVSignIn(user: account[.username], password: account[.password], isEncrypted: (try? parsed.get())?.isEncrypted ?? true)
    trust = ServerTrust(pinned: account.hostKey)
    self.partSize = max(partSize, Self.leastPart)
    pace = PartPace(start: 2, most: 4)
  }

  /// Finds out once what the server is, for everyone who asks at the same time.
  private actor Discovery {
    private var found: Layout?
    private var running: Task<Layout, any Error>?

    func layout(_ find: @escaping @Sendable () async throws -> Layout) async throws -> Layout {
      if let found { return found }
      let task = running ?? Task { try await find() }
      running = task
      do {
        let layout = try await task.value
        found = layout
        running = nil
        return layout
      } catch {
        running = nil
        throw error
      }
    }
  }

  func layout() async throws -> Layout {
    let layout = try await discovery.layout { try await self.discover() }
    known.withLock { $0 = layout }
    return layout
  }

  // MARK: Listing and reading

  func list(_ folder: String) async throws -> [CloudItem] {
    let layout = try await layout()
    let url = layout.url(folder, isFolder: true)
    let answer = try await send(
      "PROPFIND", url, name: CloudPath.name(folder), headers: ["Depth": "1", "Content-Type": Self.xml], body: Self.listing, accepting: [207])
    guard answer.http.statusCode == 207, let responses = DAVXML.multistatus(answer.data) else {
      throw folder.isEmpty ? CloudError.notWebDAV : Self.unreadable
    }
    return Self.items(responses, in: folder, at: url)
  }

  func read(_ item: CloudItem, range: Range<Int64>) async throws -> Data { try await readVersioned(item, range: range).data }

  /// With the ETag and the time of the last change, which servers send with every part.
  func readVersioned(_ item: CloudItem, range: Range<Int64>) async throws -> CloudBytes {
    guard !range.isEmpty else { return CloudBytes(data: Data()) }
    let layout = try await layout()
    // A server that ignores which part was asked for sends the whole file. A small one is cut to size, and a large one is
    // stopped, because it could fill the memory.
    let answer = try await send(
      "GET", layout.url(item.path), name: item.name, headers: ["Range": "bytes=\(range.lowerBound)-\(range.upperBound - 1)"],
      limit: range.count + (1 << 20))
    let version = CloudVersion(answer.http)
    guard answer.http.statusCode != 206 else {
      return CloudBytes(data: answer.data.count > range.count ? Data(answer.data.prefix(range.count)) : answer.data, version: version)
    }
    return CloudBytes(data: Data(answer.data.dropFirst(Int(range.lowerBound)).prefix(range.count)), version: version)
  }

  /// What's at a path, or nil if nothing is.
  func item(at path: String) async throws -> CloudItem? {
    let layout = try await layout()
    let answer: HTTPClient.Response
    do {
      answer = try await send(
        "PROPFIND", layout.url(path), name: CloudPath.name(path), headers: ["Depth": "0", "Content-Type": Self.xml], body: Self.listing,
        accepting: [207])
    } catch CloudError.notFound {
      return nil
    }
    guard answer.http.statusCode == 207, let first = DAVXML.multistatus(answer.data)?.first else { throw Self.unreadable }
    return Self.item(first, path: path)
  }

  // MARK: Changing

  func createFolder(_ path: String) async throws {
    guard !path.isEmpty else { return }
    guard CloudPath.isValidName(CloudPath.name(path)) else { throw CloudError.invalidName }
    let parent = CloudPath.parent(path)
    do {
      try await make(path)
    } catch CloudError.notFound where !parent.isEmpty {
      // A folder on the way isn't there yet: servers say so with 409.
      try await createFolder(parent)
      try await make(path)
    }
  }

  private func make(_ path: String) async throws {
    let layout = try await layout()
    let answer = try await send("MKCOL", layout.url(path, isFolder: true), name: CloudPath.name(path), accepting: [405])
    // Something has the name already, which is right if it's a folder.
    if answer.http.statusCode == 405, try await item(at: path)?.isFolder != true { throw CloudError.alreadyExists(CloudPath.name(path)) }
  }

  func delete(_ item: CloudItem) async throws {
    // The top folder is the connection itself.
    guard !item.path.isEmpty else { throw CloudError.accessDenied }
    let layout = try await layout()
    let answer = try await send("DELETE", layout.url(item.path, isFolder: item.isFolder), name: item.name, accepting: [207])
    // Some of what was in the folder couldn't be deleted.
    if answer.http.statusCode == 207 { throw CloudError.accessDenied }
  }

  func rename(_ item: CloudItem, to name: String) async throws -> CloudItem {
    guard let path = try renamedPath(item, to: name) else { return item }
    return try await relocate(item, to: path, copying: false)
  }

  func move(_ item: CloudItem, to folder: String) async throws -> CloudItem {
    guard let path = try movedPath(item, into: folder) else { return item }
    return try await relocate(item, to: path, copying: false)
  }

  func copy(_ item: CloudItem, to folder: String) async throws -> CloudItem {
    try await relocate(item, to: try copiedPath(item, into: folder), copying: true)
  }

  /// Moves or copies at the server. Nothing that's there is replaced: the server refuses a name that's taken (`Overwrite: F`),
  /// and a look before also finds one that only differs in case, or a file that's still on its way.
  private func relocate(_ item: CloudItem, to path: String, copying: Bool) async throws -> CloudItem {
    let layout = try await layout()
    if copying || path.lowercased() != item.path.lowercased() { try await ensureFree(path, besides: item) }
    var headers = ["Destination": layout.url(path, isFolder: item.isFolder).absoluteString, "Overwrite": "F"]
    if copying, item.isFolder { headers["Depth"] = "infinity" }
    let answer = try await send(
      copying ? "COPY" : "MOVE", layout.url(item.path, isFolder: item.isFolder), name: CloudPath.name(path), headers: headers, accepting: [207])
    // Some of what's in the folder couldn't go.
    if answer.http.statusCode == 207 { throw CloudError.accessDenied }
    return await moved(item, to: path)
  }

  // MARK: What else it can do

  var capabilities: CloudCapabilities {
    var result: CloudCapabilities = [.rename, .move, .copy, .space, .search]
    if let cloud = known.withLock({ $0?.cloud }) {
      result.formUnion([.share, .shareFolders])
      if cloud.hasTrash { result.insert(.trash) }
    }
    return result
  }

  /// Nextcloud and ownCloud end a public link at the start of a day, so links last whole days, and no longer than the server
  /// allows where it makes every link end. Other servers have no links.
  var linkLifetimes: [CloudLinkLifetime] {
    guard let cloud = known.withLock({ $0?.cloud }) else { return [] }
    let all: [CloudLinkLifetime] = [.unlimited, .day, .week, .month]
    guard let most = cloud.mostLinkDays else { return all }
    return all.filter { lifetime in lifetime.duration.map { Int($0 / 86_400) <= most } ?? false }
  }

  /// The quota of RFC 4331, where the server states it.
  func space() async throws -> CloudSpace {
    let layout = try await layout()
    let answer = try await send("PROPFIND", layout.root, name: "", headers: ["Depth": "0", "Content-Type": Self.xml], body: Self.quota, accepting: [207])
    guard answer.http.statusCode == 207, let first = DAVXML.multistatus(answer.data)?.first else { throw Self.unreadable }
    // Nextcloud says -3 for no limit and -2 for not known.
    func value(_ name: String) -> Int64? { first.properties[.dav(name)].flatMap { Int64($0.text) }.flatMap { $0 >= 0 ? $0 : nil } }
    let available = value("quota-available-bytes"), used = value("quota-used-bytes")
    guard available != nil || used != nil else { throw CloudError.unsupported }
    var total: Int64?
    if let available, let used, case let (sum, false) = available.addingReportingOverflow(used) { total = sum }
    return CloudSpace(total: total, used: used, available: available)
  }

  /// Nextcloud searches by itself (RFC 5323). Elsewhere the folders are looked through.
  func search(_ text: String, in folder: String) async throws -> [CloudItem] {
    guard let query = CloudSearch.query(text) else { return [] }
    let layout = try await layout()
    guard let cloud = layout.cloud, cloud.isNextcloud else { return try await searchByWalking(query, in: folder) }
    let scope = ["files", cloud.user, cloud.folder, folder].filter { !$0.isEmpty }.joined(separator: "/")
    let literal = DAVXML.escape("%" + query.replacingOccurrences(of: "%", with: "").replacingOccurrences(of: "_", with: "") + "%")
    let body = Data(
      """
      <?xml version="1.0" encoding="utf-8"?>
      <d:searchrequest xmlns:d="DAV:" xmlns:oc="http://owncloud.org/ns"><d:basicsearch>\
      <d:select><d:prop><d:resourcetype/><d:getcontentlength/><d:getlastmodified/><oc:fileid/></d:prop></d:select>\
      <d:from><d:scope><d:href>/\(DAVXML.escape(scope))</d:href><d:depth>infinity</d:depth></d:scope></d:from>\
      <d:where><d:like><d:prop><d:displayname/></d:prop><d:literal>\(literal)</d:literal></d:like></d:where>\
      <d:orderby/><d:limit><d:nresults>\(CloudSearch.most)</d:nresults></d:limit></d:basicsearch></d:searchrequest>
      """.utf8)
    let answer: HTTPClient.Response
    do {
      answer = try await send(
        "SEARCH", Layout.url(cloud.base, "remote.php/dav", isFolder: true), name: CloudPath.name(folder), headers: ["Content-Type": Self.xml],
        body: body, accepting: [207])
    } catch let error as CloudError {
      // A server that doesn't search, or not like this, is looked through instead.
      switch error {
      case .notWebDAV, .unsupported, .accessDenied, .server: return try await searchByWalking(query, in: folder)
      default: throw error
      }
    }
    guard answer.http.statusCode == 207, let responses = DAVXML.multistatus(answer.data) else { return try await searchByWalking(query, in: folder) }
    let root = Self.segments(of: layout.root.path(percentEncoded: true)) ?? []
    var found: [CloudItem] = []
    for response in responses {
      guard let segments = Self.segments(ofHref: response.href), segments.count > root.count, Array(segments.prefix(root.count)) == root else { continue }
      let names = Array(segments.dropFirst(root.count))
      guard names.allSatisfy(CloudPath.isValidName), let name = names.last, CloudSearch.matches(name, query) else { continue }
      let path = names.joined(separator: "/")
      guard folder.isEmpty || path.hasPrefix(folder + "/"), let item = Self.item(response, path: path) else { continue }
      found.append(item)
      if found.count >= CloudSearch.most { break }
    }
    return found
  }

  /// A public link of Nextcloud or ownCloud, which only lets people look. One that's there already is used again.
  func shareLink(for item: CloudItem) async throws -> URL { try await publicLink(for: item, chosen: nil) }

  /// The same, for as long as chosen. One that's there already is only used again if it ends on the same day: a link that
  /// someone may be using isn't shortened or made longer, so another one is made.
  func shareLink(for item: CloudItem, lasting lifetime: CloudLinkLifetime) async throws -> URL {
    try await publicLink(for: item, chosen: .some(Self.expiry(of: lifetime)))
  }

  /// The day a link that's chosen to last this long ends on, as Nextcloud takes it ("2026-01-31"), or nil for one that
  /// doesn't end. Nextcloud ends links at the start of that day, so it's the day after the time is up, in UTC.
  static func expiry(of lifetime: CloudLinkLifetime, from now: Date = .now) -> String? {
    guard let end = lifetime.end(from: now) else { return nil }
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(secondsFromGMT: 0) ?? calendar.timeZone
    guard let day = calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: end)) else { return nil }
    let parts = calendar.dateComponents([.year, .month, .day], from: day)
    func two(_ value: Int?) -> String {
      let text = String(value ?? 0)
      return text.count < 2 ? "0" + text : text
    }
    return "\(parts.year ?? 0)-\(two(parts.month))-\(two(parts.day))"
  }

  /// `chosen` is the day the link ends on, nil inside for one that doesn't, or nil for the server's usual link.
  private func publicLink(for item: CloudItem, chosen: String??) async throws -> URL {
    let layout = try await layout()
    guard let cloud = layout.cloud else { throw CloudError.unsupported }
    let path = "/" + [cloud.folder, item.path].filter { !$0.isEmpty }.joined(separator: "/")
    let shares = Layout.url(cloud.base, "ocs/v2.php/apps/files_sharing/api/v1/shares", isFolder: false)
    var asking = URLComponents(url: shares, resolvingAgainstBaseURL: false)
    asking?.queryItems = [.init(name: "format", value: "json"), .init(name: "path", value: path), .init(name: "reshares", value: "false")]
    if let url = asking?.url, let existing = try? await send("GET", url, name: item.name, headers: ["OCS-APIRequest": "true"], limit: 1 << 20) {
      let data = (existing.data.json?["ocs"] as? [String: Any])?["data"] as? [[String: Any]] ?? []
      let fitting = data.first { share in
        guard (share["share_type"] as? NSNumber)?.intValue == 3 else { return false }
        // "2026-01-31 00:00:00", or null for a link that doesn't end.
        guard let chosen else { return true }
        return (share["expiration"] as? String).map { String($0.prefix(10)) } == chosen
      }
      if let link = fitting?["url"] as? String, let url = Self.link(link) { return url }
    }
    guard let url = URL(string: shares.absoluteString + "?format=json") else { throw CloudError.unsupported }
    var form = URLComponents()
    form.queryItems = [.init(name: "path", value: path), .init(name: "shareType", value: "3"), .init(name: "permissions", value: "1")]
    if let chosen, let day = chosen { form.queryItems?.append(.init(name: "expireDate", value: day)) }
    let body = Data((form.percentEncodedQuery ?? "").replacingOccurrences(of: "+", with: "%2B").utf8)
    let answer = try await send(
      "POST", url, name: item.name, headers: ["OCS-APIRequest": "true", "Content-Type": "application/x-www-form-urlencoded"], body: body, limit: 1 << 20)
    guard let link = ((answer.data.json?["ocs"] as? [String: Any])?["data"] as? [String: Any])?["url"] as? String, let made = Self.link(link)
    else { throw Self.unreadable }
    return made
  }

  /// A link the server made, if it's an address of its own: nothing else is handed to anyone.
  private static func link(_ text: String) -> URL? {
    guard text.utf8.count <= 2_048, let url = URL(string: text), ["https", "http"].contains(url.scheme?.lowercased() ?? ""), url.host() != nil else {
      return nil
    }
    return url
  }

  // MARK: Writing

  func write(
    to path: String, size: Int64?, resuming checkpoint: CloudCheckpoint?, progress: @escaping @Sendable (Int64) -> Void
  ) async throws -> any CloudWriter {
    let layout = try await layout()
    guard CloudPath.isValidName(CloudPath.name(path)) else { throw CloudError.invalidName }
    guard let uploads = layout.cloud?.uploads else {
      // Without parts nothing can be continued, so it starts again.
      try await createFolder(CloudPath.parent(path))
      return try await WebDAVStreamWriter.make(self, path: path, layout: layout, size: size, progress: progress)
    }
    if checkpoint == nil { try await createFolder(CloudPath.parent(path)) }
    return try await writeInParts(to: path, size: size, uploads: uploads, layout: layout, resuming: checkpoint, progress: progress)
  }

  /// Nextcloud's and ownCloud's uploads in parts: a folder of the parts, named by their number, which is put together into
  /// the file at the end. A file that fits in one part goes in one request instead.
  private func writeInParts(
    to path: String, size: Int64?, uploads: URL, layout: Layout, resuming checkpoint: CloudCheckpoint?, progress: @escaping @Sendable (Int64) -> Void
  ) async throws -> any CloudWriter {
    let name = CloudPath.name(path), destination = layout.url(path)
    var bytes = partSize
    // Large files need larger parts to fit into the parts there can be, in whole megabytes.
    if let size, size > bytes * Int64(Self.mostParts) {
      let megabyte: Int64 = 1_048_576
      bytes = (size / Int64(Self.mostParts) / megabyte + 1) * megabyte
    }
    if let largest = layout.cloud?.largestPart, largest >= Self.leastPart {
      bytes = min(bytes, largest)
      if let size, size > bytes * Int64(Self.mostParts) { throw CloudError.fileTooLarge }
    }
    let atOnce = min(max(layout.cloud?.atOnce ?? 3, 1), 4)
    var service = PartService(path: path, size: size, partSize: bytes, atOnce: atOnce) { path, body, sums, sent in
      // It's only made where nothing has its name, and Nextcloud works out the checksum of what it got.
      var headers = ["If-None-Match": "*", "X-Hash": "sha256"]
      if let sha1 = sums[.sha1] { headers["OC-Checksum"] = "SHA1:" + sha1.hexString }
      return try await self.send("PUT", layout.url(path), name: CloudPath.name(path), headers: headers, body: body, attempts: 5, progress: sent)
    } begin: {
      guard let folder = URL(string: uploads.absoluteString + "swirl-" + UUID().uuidString.lowercased()) else { throw CloudError.busy }
      try await self.send("MKCOL", folder, name: name, headers: ["Destination": destination.absoluteString])
      return folder.absoluteString
    } part: { upload, part, sent in
      try await self.sendPart(upload, part, size: size, destination: destination, name: name, sent: sent)
    } complete: { upload, parts, sums in
      try await self.assemble(upload, parts: parts, sums: sums, path: path, layout: layout)
    } abort: { upload in
      guard let url = URL(string: upload + "/") else { return }
      _ = try? await self.send("DELETE", url, name: name, attempts: 1)
    } check: { arrival in
      try await self.check(arrival, layout: layout)
    }
    service.partSums = [.sha256]
    service.fileSums = [.sha256, .sha1]
    service.rename = { try await self.freeName(like: $0) }
    service.pace = pace
    service.ledger = .init(owner: owner, kind: .webdav)
    return try await PartWriter.make(service, resuming: checkpoint, progress: progress)
  }

  /// Sends one part. Nextcloud says the checksum of what it got, and a part that arrived otherwise than it was sent goes again
  /// under the same number.
  private func sendPart(
    _ upload: String, _ part: PartService.Part, size: Int64?, destination: URL, name: String, sent: @escaping @Sendable (Int64) -> Void
  ) async throws -> PartRecord {
    guard part.index < Self.mostParts else { throw CloudError.fileTooLarge }
    let number = String(part.index + 1), tag = String(repeating: "0", count: max(5 - number.count, 0)) + number
    guard let url = URL(string: upload + "/" + tag) else { throw CloudError.busy }
    var headers = ["Destination": destination.absoluteString, "X-Hash": "sha256"]
    // Then it checks its quota at the first part, not only at the end.
    if let size { headers["OC-Total-Length"] = String(size) }
    let ours = part.sums[.sha256], count = Int64(part.data.count)
    for _ in 0..<3 {
      let answer = try await send("PUT", url, name: name, headers: headers, body: part.data, attempts: 5, progress: sent)
      guard let ours, let stated = Self.hash(answer) else { return PartRecord(tag: tag, sha256: ours?.base64EncodedString(), size: count) }
      if stated == ours { return PartRecord(tag: tag, sha256: ours.base64EncodedString(), size: count, isConfirmed: true) }
    }
    throw CloudError.damaged(name)
  }

  /// Puts the parts together into the file. If its name was taken meanwhile, the parts become a file with another free name.
  private func assemble(
    _ upload: String, parts: [PartRecord], sums: [Checksum: Data], path: String, layout: Layout
  ) async throws -> (path: String, answer: HTTPClient.Response?) {
    guard let file = URL(string: upload + "/.file") else { throw CloudError.busy }
    let total = parts.reduce(Int64(0)) { $0 + ($1.size ?? 0) }
    var headers = ["Overwrite": "F", "OC-Total-Length": String(total), "X-Hash": "sha256"]
    if let sha1 = sums[.sha1] { headers["OC-Checksum"] = "SHA1:" + sha1.hexString }
    var target = path, tried: [String] = []
    for _ in 0..<4 {
      headers["Destination"] = layout.url(target).absoluteString
      let answer: HTTPClient.Response
      do {
        answer = try await send("MOVE", file, name: CloudPath.name(target), headers: headers, attempts: 3, accepting: [400])
      } catch CloudError.alreadyExists {
        tried.append(CloudPath.name(target))
        let parent = CloudPath.parent(target), there = (try? await list(parent)) ?? []
        target = CloudPath.join(parent, CloudPath.available(CloudPath.name(path), among: CloudPath.taken(there) + tried))
        continue
      } catch CloudError.notFound {
        // The answer to a move that worked can get lost, and then the parts are gone. What's there says whether it's the file.
        if let found = try await item(at: target), found.size == total { return (target, nil) }
        throw CloudError.damaged(CloudPath.name(path))
      }
      // Nextcloud checks that the parts add up to the size the upload said. Servers that keep the parts at their destination
      // from the start can't put them under another name.
      if answer.http.statusCode == 400 { throw target == path ? CloudError.damaged(CloudPath.name(path)) : CloudError.alreadyExists(CloudPath.name(path)) }
      return (target, answer)
    }
    throw CloudError.alreadyExists(CloudPath.name(path))
  }

  /// Compares what arrived with what was sent: Nextcloud's checksum of the whole file where it said one, and the size. What
  /// isn't the same is removed, if it's known to be this upload's.
  func check(_ arrival: PartService.Arrival, layout: Layout) async throws -> CloudVerification {
    let name = CloudPath.name(arrival.path)
    // Made by this upload's own request, which nothing else could have answered.
    let isOwn = arrival.answer != nil
    func damaged() async -> CloudError {
      if isOwn { _ = try? await send("DELETE", layout.url(arrival.path), name: name, attempts: 2) }
      return CloudError.damaged(name)
    }
    let stated = arrival.answer.flatMap(Self.hash), ours = arrival.sums[.sha256]
    if let stated, let ours, stated != ours { throw await damaged() }
    guard let found = try await item(at: arrival.path), !found.isFolder else { throw CloudError.damaged(name) }
    if let size = found.size, size != arrival.size { throw await damaged() }
    if stated != nil, ours != nil { return .checked }
    if let parts = arrival.parts, !parts.isEmpty, parts.allSatisfy(\.isConfirmed), found.size == arrival.size { return .checked }
    return found.size == arrival.size ? .sizeMatches : .notChecked
  }

  /// The SHA-256 that Nextcloud worked out of what it got, if it was asked to (`X-Hash`).
  static func hash(_ answer: HTTPClient.Response) -> Data? {
    answer.http.value(forHTTPHeaderField: "X-Hash-SHA256").flatMap { Data(hexString: $0.trimmingCharacters(in: .whitespaces)) }.flatMap {
      $0.count == 32 ? $0 : nil
    }
  }

  // MARK: Requests

  /// One request, signed in, with the certificate the person trusts, and tried again where that helps.
  /// - Parameters:
  ///   - accepting: Statuses besides 2xx that are answers rather than problems.
  ///   - signed: Whether the name and password go with it. What anyone may ask goes without.
  ///   - pipe: A body that's sent while it's made. Such a request isn't tried again.
  @discardableResult
  func send(
    _ method: String, _ url: URL, name: String, headers: [String: String] = [:], body: Data? = nil, pipe: BodyPipe? = nil, attempts: Int = 3,
    limit: Int = HTTPClient.answerLimit, signed: Bool = true, accepting: Set<Int> = [], progress: (@Sendable (Int64) -> Void)? = nil
  ) async throws -> HTTPClient.Response {
    let address = try self.address.get()
    var tries = 0
    while true {
      tries += 1
      let answer: HTTPClient.Response
      do {
        answer = try await ServerTrust.$current.withValue(trust) {
          try await HTTPClient.send(attempts: pipe == nil ? attempts : 1, body: body, limit: limit, progress: progress) { response in
            let status = response.http.statusCode
            if response.http.isSuccess || accepting.contains(status) || (signed && status == 401) { return nil }
            return Self.problem(response, name)
          } request: { [signIn] in
            var request = URLRequest(url: url)
            request.httpMethod = method
            for (header, value) in headers { request.setValue(value, forHTTPHeaderField: header) }
            if signed, let authorization = signIn.authorization(method: method, url: url) { request.setValue(authorization, forHTTPHeaderField: "Authorization") }
            if let pipe {
              request.httpBodyStream = pipe.input
              // The body comes as fast as it's made, which can be slow.
              request.timeoutInterval = 300
            }
            return request
          }
        }
      } catch CloudError.untrustedCertificate {
        throw trustProblem(address.host)
      }
      guard signed, answer.http.statusCode == 401, !accepting.contains(401) else { return answer }
      // The server said how it wants to be signed in to, or it refused the name and password.
      guard tries < 3, signIn.learn(from: answer.http) else { throw CloudError.invalidCredentials }
      // A body that went already can't go again. Whoever made it starts again, signed in the right way.
      if pipe != nil { throw CloudError.busy }
    }
  }

  /// What to say about a certificate the system doesn't trust: the person can say yes to it, unless they said yes to another.
  private func trustProblem(_ host: String) -> CloudError {
    guard let fingerprint = trust.refused else { return .untrustedCertificate }
    return trust.pinned == nil ? .unknownServer(host: host, fingerprint: fingerprint) : .serverChanged
  }

  static func problem(_ response: HTTPClient.Response, _ name: String) -> CloudError {
    let sabre = DAVName(namespace: DAVName.sabre, name: "exception")
    switch response.http.statusCode {
    case 400 where DAVXML.text(of: sabre, in: response.data)?.contains("InvalidPath") == true: return .invalidName
    case 401: return .invalidCredentials
    case 403: return .accessDenied
    case 404, 410: return .notFound(name)
    // A folder on the way to it isn't there (RFC 4918, 9.3.1 and 9.7.1).
    case 409: return .notFound(name)
    case 412: return .alreadyExists(name)
    case 413: return .fileTooLarge
    case 414: return .invalidName
    case 423: return .busy
    case 405, 501: return .notWebDAV
    case 507: return .storageFull
    default:
      let message = DAVXML.text(of: DAVName(namespace: DAVName.sabre, name: "message"), in: response.data).map(Self.shown) ?? ""
      return .server(message.isEmpty ? HTTPURLResponse.localizedString(forStatusCode: response.http.statusCode) : message)
    }
  }

  /// A server's own words, short and without control characters.
  static func shown(_ text: String) -> String {
    var shown = String.UnicodeScalarView(), count = 0
    for scalar in text.unicodeScalars where scalar.value >= 32 && scalar.value != 127 {
      guard count < 300 else { break }
      shown.append(scalar)
      count += 1
    }
    return String(shown)
  }

  static var unreadable: CloudError { .server(String(localized: "The server’s answer couldn’t be read.")) }

  // MARK: Answers

  /// What a listing asks for: only what it needs.
  static let listing = Data(
    """
    <?xml version="1.0" encoding="utf-8"?>
    <d:propfind xmlns:d="DAV:" xmlns:oc="http://owncloud.org/ns"><d:prop><d:resourcetype/><d:getcontentlength/><d:getlastmodified/>\
    <oc:fileid/><oc:size/></d:prop></d:propfind>
    """.utf8)
  static let quota = Data(
    """
    <?xml version="1.0" encoding="utf-8"?>
    <d:propfind xmlns:d="DAV:"><d:prop><d:quota-available-bytes/><d:quota-used-bytes/></d:prop></d:propfind>
    """.utf8)
  static let principal = Data(
    """
    <?xml version="1.0" encoding="utf-8"?>
    <d:propfind xmlns:d="DAV:"><d:prop><d:current-user-principal/></d:prop></d:propfind>
    """.utf8)

  /// The files and folders right inside a folder, from the responses about them. Responses about anything else are left out.
  static func items(_ responses: [DAVResponse], in folder: String, at url: URL) -> [CloudItem] {
    guard let base = segments(of: url.path(percentEncoded: true)) else { return [] }
    var names = Set<String>(), items: [CloudItem] = []
    for response in responses {
      guard let path = segments(ofHref: response.href), path.count == base.count + 1, Array(path.prefix(base.count)) == base, let name = path.last,
        CloudPath.isValidName(name), !names.contains(name), let item = item(response, path: CloudPath.join(folder, name))
      else { continue }
      names.insert(name)
      items.append(item)
    }
    return items
  }

  static func item(_ response: DAVResponse, path: String) -> CloudItem? {
    let properties = response.properties
    // A response with only a status says nothing about it.
    guard !properties.isEmpty else { return nil }
    let isFolder = properties[.dav("resourcetype")]?.children.contains(.dav("collection")) == true
    let size = isFolder ? nil : properties[.dav("getcontentlength")].flatMap { Int64($0.text) }.flatMap { $0 >= 0 ? $0 : nil }
    let modified = properties[.dav("getlastmodified")].flatMap { httpDate($0.text) }
    let id = properties[.owncloud("fileid")]?.text.prefix(128).filter { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
    return CloudItem(path: path, isFolder: isFolder, size: size, modified: modified, remoteID: id.flatMap { $0.isEmpty ? nil : String($0) })
  }

  /// The names in a path, decoded. Nil if one of them can't be, or is "." or "..".
  static func segments(of path: String) -> [String]? {
    var result: [String] = []
    for segment in path.split(separator: "/") {
      guard let decoded = segment.removingPercentEncoding, decoded != ".", decoded != "..", !decoded.isEmpty else { return nil }
      result.append(decoded)
    }
    return result
  }

  /// The names in an href, which can be a path or a whole address.
  static func segments(ofHref href: String) -> [String]? {
    var path = Substring(href)
    if let scheme = path.range(of: "://") {
      let rest = path[scheme.upperBound...]
      guard let slash = rest.firstIndex(of: "/") else { return [] }
      path = rest[slash...]
    }
    guard path.hasPrefix("/") else { return nil }
    if let end = path.firstIndex(where: { $0 == "?" || $0 == "#" }) { path = path[..<end] }
    return segments(of: String(path))
  }

  /// Dates as HTTP writes them (RFC 9110, 5.6.7), such as "Sun, 06 Nov 1994 08:49:37 GMT", or as ISO 8601.
  static func httpDate(_ text: String) -> Date? {
    let parts = text.split(separator: " ")
    let months = ["jan", "feb", "mar", "apr", "may", "jun", "jul", "aug", "sep", "oct", "nov", "dec"]
    guard parts.count == 6, let day = Int(parts[1]), let year = Int(parts[3]), let month = months.firstIndex(of: parts[2].lowercased()) else {
      return try? Date(text, strategy: .iso8601)
    }
    let time = parts[4].split(separator: ":").compactMap { Int($0) }
    guard time.count == 3, (1...31).contains(day), (1970...9999).contains(year), (0..<24).contains(time[0]), (0..<60).contains(time[1]),
      (0...60).contains(time[2])
    else { return nil }
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(secondsFromGMT: 0) ?? .current
    return calendar.date(from: DateComponents(year: year, month: month + 1, day: day, hour: time[0], minute: time[1], second: time[2]))
  }
}
