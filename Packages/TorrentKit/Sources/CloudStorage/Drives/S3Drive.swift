#if os(Android) || os(Linux)
import Crypto
import CryptoExtras
#else
import CryptoKit
#endif
import Foundation
import Synchronization

/// Amazon S3 and the services that speak its language: Backblaze B2, Cloudflare R2 and Google Cloud
/// Storage. Folders don't really exist there: they're the parts of a name before each "/".
final class S3Drive: CloudDrive {
  struct Endpoint: Sendable {
    var url: URL
    var region: String
  }

  /// What each of these services does of what Amazon added to S3 later, from their own documentation. A service that
  /// refuses one of them anyway is noted not to have it, and the request goes again without.
  struct Flavor: Sendable, Equatable {
    /// SHA-256 checksums of whole files and of each part, which the service checks and states (`x-amz-checksum-sha256`).
    /// Backblaze refuses them, and Google's XML API doesn't know them.
    var hasChecksums: Bool
    /// A file is only created if nothing has its name yet, also when it's put together from parts (`If-None-Match: *`).
    /// Backblaze answers that it isn't implemented.
    var hasCondition: Bool
    /// Google's condition for files sent in one go (`x-goog-if-generation-match: 0`). Its uploads in parts have none.
    var hasGenerationMatch: Bool
    /// ETags are the MD5 of a file or part, whatever the bucket's encryption. Amazon's aren't with keys of its key service.
    var tagsAreMD5: Bool
    /// The ETag of a file in parts is the MD5 of its parts' MD5s, followed by their number. Only Amazon promises it.
    var hasPartTagRule: Bool
    /// HEAD says the SHA-256 checksum when asked to.
    var hasChecksumMode: Bool
    /// Answers state CRC32C and MD5 in `x-goog-hash`. A file put together from parts only has the CRC32C.
    var hasGoogleHash: Bool

    static func of(_ provider: CloudProvider) -> Flavor {
      switch provider {
      case .backblaze:
        Flavor(
          hasChecksums: false, hasCondition: false, hasGenerationMatch: false, tagsAreMD5: true, hasPartTagRule: false, hasChecksumMode: false,
          hasGoogleHash: false)
      case .r2:
        Flavor(
          hasChecksums: true, hasCondition: true, hasGenerationMatch: false, tagsAreMD5: false, hasPartTagRule: false, hasChecksumMode: false,
          hasGoogleHash: false)
      case .gcs:
        Flavor(
          hasChecksums: false, hasCondition: false, hasGenerationMatch: true, tagsAreMD5: true, hasPartTagRule: false, hasChecksumMode: false,
          hasGoogleHash: true)
      default:
        Flavor(
          hasChecksums: true, hasCondition: true, hasGenerationMatch: false, tagsAreMD5: false, hasPartTagRule: true, hasChecksumMode: true,
          hasGoogleHash: false)
      }
    }
  }

  /// Something a request may use that not every service has.
  private enum Feature: Sendable {
    case checksums, condition

    var headers: Set<String> {
      switch self {
      case .checksums: ["x-amz-checksum-sha256", "x-amz-checksum-algorithm", "x-amz-checksum-mode"]
      case .condition: ["if-none-match", "x-goog-if-generation-match"]
      }
    }
  }

  // Internal for what the browser does (S3Drive+Manage.swift).
  let keyID: String
  let secret: String
  let bucket: String
  let endpoint: EndpointFinder
  /// Uploads larger than this are sent in parts of this size. S3's smallest is 5 MB.
  private let partSize: Int64
  /// Backblaze keeps every version of a file. Deleting one by its name only hides it there, and it still takes up space.
  private let keepsVersions: Bool
  private let flavor: Mutex<Flavor>
  /// The connection, whose unfinished uploads Swirl notes.
  let owner: UUID
  /// How many parts go at once, for all files together. S3 takes many: Amazon suggests some for each 100 MB/s.
  let pace = PartPace(most: 8)

  convenience init(_ account: CloudAccount) {
    let bucket = account[.bucket]
    switch account.provider {
    case .backblaze:
      self.init(account, bucket: bucket, endpoint: EndpointFinder(backblaze: account[.keyID], key: account[.secretKey]))
    case .r2:
      // Buckets in a jurisdiction have their own address, which can be pasted instead of the account ID.
      let id = account[.accountID]
      let host = id.contains(".") ? (URL(string: id)?.host() ?? id.split(separator: "/").first.map(String.init) ?? id) : "\(id).r2.cloudflarestorage.com"
      self.init(account, bucket: bucket, endpoint: EndpointFinder(host: host, region: "auto"))
    case .gcs:
      self.init(account, bucket: bucket, endpoint: EndpointFinder(host: "storage.googleapis.com", region: "auto"))
    default:
      let region = account[.region].lowercased()
      self.init(
        account, bucket: bucket,
        endpoint: EndpointFinder(host: "s3.\(region).amazonaws.com" + (region.hasPrefix("cn-") ? ".cn" : ""), region: region))
    }
  }

  init(_ account: CloudAccount, bucket: String, endpoint: EndpointFinder, partSize: Int64 = 8 * 1024 * 1024, flavor: Flavor? = nil) {
    keyID = account[.keyID]
    secret = account[.secretKey]
    self.bucket = bucket
    self.endpoint = endpoint
    self.partSize = partSize
    keepsVersions = account.provider == .backblaze
    self.flavor = Mutex(flavor ?? Flavor.of(account.provider))
    owner = account.id
  }

  /// What this service is known to do now.
  var currentFlavor: Flavor { flavor.withLock { $0 } }

  // MARK: Files

  func list(_ folder: String) async throws -> [CloudItem] {
    let prefix = folder.isEmpty ? "" : folder + "/"
    var items: [CloudItem] = []
    try await pages(prefix: prefix, delimiter: "/", most: CloudWalk.most) { page in
      // Only what's right inside the folder, with names that work everywhere: paths are made of them, also on this device.
      for group in page.all("CommonPrefixes") {
        guard let key = group.text("Prefix"), key.hasPrefix(prefix), key.hasSuffix("/"), CloudPath.isValidName(String(key.dropFirst(prefix.count).dropLast()))
        else { continue }
        items.append(CloudItem(path: String(key.dropLast()), isFolder: true))
      }
      for entry in page.all("Contents") {
        guard let key = entry.text("Key"), key.hasPrefix(prefix), CloudPath.isValidName(String(key.dropFirst(prefix.count))) else { continue }
        items.append(
          CloudItem(path: key, isFolder: false, size: entry.text("Size").flatMap(Int64.init), modified: entry.text("LastModified").flatMap(Self.date)))
      }
    }
    return items
  }

  func createFolder(_ path: String) async throws {
    // An empty object whose name ends in "/" is how every S3 app shows an empty folder.
    try await send("PUT", key: path + "/", body: Data())
  }

  func delete(_ item: CloudItem) async throws {
    if keepsVersions { return try await deleteEveryVersion(of: item) }
    guard item.isFolder else {
      try await send("DELETE", key: item.path)
      return
    }
    var keys: [String] = []
    try await pages(prefix: item.path + "/", delimiter: nil) { keys += $0.all("Contents").compactMap { $0.text("Key") } }
    try await forEachConcurrently(keys) { try await self.send("DELETE", key: $0) }
  }

  /// Deletes files for good, along with older versions that would otherwise show up again in their place.
  private func deleteEveryVersion(of item: CloudItem) async throws {
    let prefix = item.isFolder ? item.path + "/" : item.path
    var versions: [String: [String]] = [:]
    var next: (key: String, version: String?)?
    repeat {
      var query = ["versions": "", "prefix": prefix]
      query["key-marker"] = next?.key
      query["version-id-marker"] = next?.version
      let answer = try await send("GET", key: "", query: query)
      guard let page = XMLElement.parse(answer.data) else { throw CloudError.busy }
      // Newest first. What hides a file is listed like a version of it.
      for entry in page.all("Version") + page.all("DeleteMarker") {
        guard let key = entry.text("Key"), let id = entry.text("VersionId"), item.isFolder || key == item.path else { continue }
        versions[key, default: []].append(id)
      }
      let after: (key: String, version: String?)? =
        page.text("IsTruncated") == "true" ? page.text("NextKeyMarker").map { ($0, page.text("NextVersionIdMarker")) } : nil
      // A service that answers with the same place again would never get to the end.
      if let after, let before = next, after == before { break }
      next = after
      // They're in order, so once other files follow, there are no more of this one.
      if !item.isFolder, let key = next?.key, key != item.path { next = nil }
    } while next != nil
    // The newest goes last: if something fails on the way, no older one takes its place.
    try await forEachConcurrently(Array(versions)) { key, ids in
      for id in ids.reversed() { try await self.send("DELETE", key: key, query: ["versionId": id]) }
    }
  }

  func read(_ item: CloudItem, range: Range<Int64>) async throws -> Data { try await readVersioned(item, range: range).data }

  /// With the ETag and the time of the last change S3 sends with every part.
  func readVersioned(_ item: CloudItem, range: Range<Int64>) async throws -> CloudBytes {
    let endpoint = try await endpoint.find()
    return try await HTTPClient.readPart(range) { response in
      response.http.isSuccess
        ? nil : self.problem(XMLElement.parse(response.data), status: response.http.statusCode, http: response.http, key: item.path)
    } request: {
      try S3Signer(keyID: self.keyID, secret: self.secret, region: endpoint.region)
        .request(
          "GET", endpoint: endpoint.url, path: self.bucket + "/" + item.path,
          headers: ["range": "bytes=\(range.lowerBound)-\(range.upperBound - 1)"])
    }
  }

  // MARK: Uploading

  func write(
    to path: String, size: Int64?, resuming checkpoint: CloudCheckpoint?, progress: @escaping @Sendable (Int64) -> Void
  ) async throws -> any CloudWriter {
    if let size, size > 5 * 1024 * 1024 * 1024 * 1024 { throw CloudError.fileTooLarge }
    if checkpoint == nil { await cancelUnfinishedUploads(of: path) }
    // An upload that was begun with checksums needs them for every part, and to be finished.
    let checksums = Switch(checkpoint.map { $0.parts?.first?.sha256 != nil } ?? currentFlavor.hasChecksums)
    var service = PartService(path: path, size: size, partSize: Self.partSize(for: size, smallest: partSize, atMost: 10_000)) { path, body, sums, sent in
      try await self.putWhole(path, body, sums, checksums: checksums, sent: sent)
    } begin: {
      try await self.begin(path, checksums: checksums)
    } part: { id, part, sent in
      try await self.sendPart(path, id, part, checksums: checksums, sent: sent)
    } complete: { id, parts, _ in
      try await self.complete(path, id, parts)
    } abort: { id in
      // Parts that were already sent would be stored, and charged for, until they're cancelled.
      _ = try? await self.send("DELETE", key: path, query: ["uploadId": id])
    } check: { arrival in
      try await self.check(arrival, checksums: checksums.isOn)
    }
    service.partSums = checksums.isOn ? [.md5, .sha256] : [.md5]
    service.fileSums = currentFlavor.hasGoogleHash ? [.crc32c] : []
    service.rename = { try await self.freeName(like: $0) }
    service.pace = pace
    service.atOnce = pace.most
    service.ledger = .init(owner: owner, kind: .s3)
    // Parts that the system sends go as presigned requests, which need no keys.
    service.prepare = { id, part in try await self.prepare(path, id, part, checksums: checksums) }
    service.accept = { _, part, answer in try self.accept(path, part, answer, checksums: checksums) }
    return try await PartWriter.make(service, resuming: checkpoint, progress: progress)
  }

  /// The smallest size, in whole megabytes, that keeps a file within the number of parts allowed. When
  /// its size isn't known, there's room for more than any web download needs.
  static func partSize(for size: Int64?, smallest: Int64, atMost count: Int64) -> Int64 {
    guard let size else { return smallest * 2 }
    let needed = size / (count * 9 / 10)
    return needed < smallest ? smallest : (needed / 1_048_576 + 1) * 1_048_576
  }

  private func putWhole(
    _ path: String, _ body: Data, _ sums: [Checksum: Data], checksums: Switch, sent: @escaping @Sendable (Int64) -> Void
  ) async throws -> HTTPClient.Response {
    var headers: [String: String] = [:]
    var features: Set<Feature> = []
    if checksums.isOn, let sha = sums[.sha256] {
      headers["x-amz-checksum-sha256"] = sha.base64EncodedString()
      features.insert(.checksums)
    }
    let condition = try await protection(for: path, isWhole: true)
    headers.merge(condition) { $1 }
    if !condition.isEmpty { features.insert(.condition) }
    return try await sendTrying(
      features, "PUT", key: path, headers: headers, body: body, md5: sums[.md5], attempts: 5, progress: sent,
      adapt: { refused in
        if refused.contains(.checksums) { checksums.turnOff() }
        if refused.contains(.condition), try await self.exists(path) { throw CloudError.alreadyExists(CloudPath.name(path)) }
      })
  }

  private func begin(_ path: String, checksums: Switch) async throws -> String {
    let headers = checksums.isOn ? ["x-amz-checksum-algorithm": "SHA256"] : [:]
    let start = try await sendTrying(
      checksums.isOn ? [.checksums] : [], "POST", key: path, query: ["uploads": ""], headers: headers, body: Data(),
      adapt: { if $0.contains(.checksums) { checksums.turnOff() } })
    guard let id = XMLElement.parse(start.data)?.text("UploadId") else { throw CloudError.busy }
    return id
  }

  private func sendPart(
    _ path: String, _ id: String, _ part: PartService.Part, checksums: Switch, sent: @escaping @Sendable (Int64) -> Void
  ) async throws -> PartRecord {
    let md5 = part.sums[.md5] ?? Data(Insecure.MD5.hash(data: part.data))
    let useChecksum = checksums.isOn
    let sha: Data? = useChecksum ? part.sums[.sha256] ?? Data(SHA256.hash(data: part.data)) : nil
    var headers: [String: String] = [:]
    if let sha { headers["x-amz-checksum-sha256"] = sha.base64EncodedString() }
    let flavor = currentFlavor
    // A part that the service says it got differently is sent again. Something on the way may have changed it.
    for attempt in 1...3 {
      let response = try await send(
        "PUT", key: path, query: ["partNumber": "\(part.index + 1)", "uploadId": id], headers: headers, body: part.data, md5: md5, attempts: 6,
        progress: sent)
      guard let tag = response.http.value(forHTTPHeaderField: "ETag") else { throw CloudError.busy }
      let stated = response.http.value(forHTTPHeaderField: "x-amz-checksum-sha256")
      let isSameSum: Bool? = sha.flatMap { sha in stated.map { $0 == sha.base64EncodedString() } }
      let isSameTag: Bool? = Self.isMD5Tag(tag) ? Self.normalized(tag) == md5.hexString : nil
      if isSameSum == false || (flavor.tagsAreMD5 && isSameTag == false) {
        if attempt < 3 { continue }
        throw CloudError.damaged(CloudPath.name(path))
      }
      return PartRecord(
        tag: tag, md5: md5.hexString, sha256: sha?.base64EncodedString(), size: Int64(part.data.count),
        isConfirmed: isSameSum == true || isSameTag == true)
    }
    throw CloudError.busy
  }

  private func complete(_ path: String, _ id: String, _ parts: [PartRecord]) async throws -> (path: String, answer: HTTPClient.Response?) {
    let list = parts.enumerated().map { index, part in
      "<Part><PartNumber>\(index + 1)</PartNumber><ETag>\(Self.escapeXML(part.tag))</ETag>"
        + (part.sha256.map { "<ChecksumSHA256>\($0)</ChecksumSHA256>" } ?? "") + "</Part>"
    }.joined()
    let body = Data("<CompleteMultipartUpload>\(list)</CompleteMultipartUpload>".utf8)
    let condition = try await protection(for: path, isWhole: false)
    for attempt in 1...3 {
      let done = try await sendTrying(
        condition.isEmpty ? [] : [.condition], "POST", key: path, query: ["uploadId": id], headers: condition, body: body, attempts: 5,
        adapt: { refused in
          if refused.contains(.condition), try await self.exists(path) { throw CloudError.alreadyExists(CloudPath.name(path)) }
        })
      // S3 can answer "OK" first and report a problem inside the response. One that passes by itself is tried again.
      if let answer = XMLElement.parse(done.data), answer.name == "Error" {
        let problem = self.problem(answer, status: 500, http: done.http, key: path)
        if problem.isTemporary, attempt < 3 {
          try await Task.sleep(for: .seconds(attempt))
          continue
        }
        throw problem
      }
      return (path: path, answer: .some(done))
    }
    throw CloudError.busy
  }

  /// Makes sure that an upload can't replace anything: with the service's own condition where it has one, and otherwise by
  /// looking first. That isn't certain: something could still take the name in the moment before the file is complete.
  private func protection(for path: String, isWhole: Bool) async throws -> [String: String] {
    let flavor = currentFlavor
    if flavor.hasCondition { return ["if-none-match": "*"] }
    if flavor.hasGenerationMatch, isWhole { return ["x-goog-if-generation-match": "0"] }
    if try await exists(path) { throw CloudError.alreadyExists(CloudPath.name(path)) }
    return [:]
  }

  private func exists(_ path: String) async throws -> Bool {
    do {
      _ = try await send("HEAD", key: path)
      return true
    } catch CloudError.notFound {
      return false
    }
  }

  /// Compares what arrived with what was sent, with what the service states about the file now.
  private func check(_ arrival: PartService.Arrival, checksums: Bool) async throws -> CloudVerification {
    let flavor = currentFlavor, name = CloudPath.name(arrival.path)
    let head: HTTPClient.Response
    do {
      head = try await send("HEAD", key: arrival.path, headers: flavor.hasChecksumMode && checksums ? ["x-amz-checksum-mode": "ENABLED"] : [:])
    } catch CloudError.notFound {
      throw CloudError.damaged(name)
    }
    let headers = [head.http, arrival.answer?.http].compactMap(\.self)
    func header(_ name: String) -> String? { headers.lazy.compactMap { $0.value(forHTTPHeaderField: name) }.first }
    let answer = arrival.answer.flatMap { XMLElement.parse($0.data) }
    let size = head.http.value(forHTTPHeaderField: "Content-Length").flatMap(Int64.init)
    let google = Self.googleHash(headers.compactMap { $0.value(forHTTPHeaderField: "x-goog-hash") }.joined(separator: ","))
    // Each is whether a checksum the service states of the whole file is the one of what was sent.
    var sums: [Bool] = []
    if let parts = arrival.parts {
      // Amazon's and Cloudflare's checksum of the parts' checksums, with their number.
      if let stated = answer?.text("ChecksumSHA256") ?? header("x-amz-checksum-sha256"), parts.allSatisfy({ $0.sha256 != nil }) {
        sums.append(Self.isSameComposite(stated, parts))
      }
      // The rule only holds where every part's ETag was its MD5.
      if flavor.hasPartTagRule, parts.allSatisfy({ Self.isMD5Tag($0.tag) && Self.normalized($0.tag) == $0.md5 }),
        let tag = head.http.value(forHTTPHeaderField: "ETag")
      {
        sums.append(Self.normalized(tag) == Self.partTag(parts))
      }
      if let crc = google["crc32c"], let ours = arrival.sums[.crc32c] { sums.append(crc == ours) }
    } else {
      if let stated = header("x-amz-checksum-sha256"), let ours = arrival.sums[.sha256] { sums.append(stated == ours.base64EncodedString()) }
      if let md5 = google["md5"], let ours = arrival.sums[.md5] { sums.append(md5 == ours) }
      if let crc = google["crc32c"], let ours = arrival.sums[.crc32c] { sums.append(crc == ours) }
      if let tag = header("ETag"), Self.isMD5Tag(tag), let ours = arrival.sums[.md5] {
        let isSame = Self.normalized(tag) == ours.hexString
        // Amazon's ETags aren't MD5s in buckets encrypted with its key service, so a different one says nothing there.
        if isSame || flavor.tagsAreMD5 { sums.append(isSame) }
      }
    }
    if sums.contains(false) || size.map({ $0 != arrival.size }) == true {
      // Only this upload's version, where the service keeps several, so nothing else is touched. The answer to saving it names
      // that one, and HEAD only the newest.
      let version = arrival.answer?.http.value(forHTTPHeaderField: "x-amz-version-id") ?? head.http.value(forHTTPHeaderField: "x-amz-version-id")
      _ = try? await send("DELETE", key: arrival.path, query: version.map { ["versionId": $0] } ?? [:])
      throw CloudError.damaged(name)
    }
    if !sums.isEmpty { return .checked }
    if size == arrival.size { return arrival.parts?.allSatisfy(\.isConfirmed) == true ? .checked : .sizeMatches }
    return .notChecked
  }

  static func isMD5Tag(_ tag: String) -> Bool {
    let tag = normalized(tag)
    return tag.count == 32 && Data(hexString: tag) != nil
  }

  static func normalized(_ tag: String) -> String {
    tag.trimmingCharacters(in: CharacterSet(charactersIn: "\" ").union(.whitespaces)).lowercased()
  }

  /// Amazon's rule for the ETag of a file in parts.
  static func partTag(_ parts: [PartRecord]) -> String {
    let joined = parts.reduce(into: Data()) { $0 += Data(hexString: $1.md5 ?? "") ?? Data() }
    return Data(Insecure.MD5.hash(data: joined)).hexString + "-\(parts.count)"
  }

  /// Whether a stated composite checksum, such as "zv1…Q=-3", is the SHA-256 of the parts' SHA-256s.
  static func isSameComposite(_ stated: String, _ parts: [PartRecord]) -> Bool {
    var value = Substring(stated.trimmingCharacters(in: .whitespaces))
    if let dash = value.lastIndex(of: "-"), let count = Int(value[value.index(after: dash)...]) {
      guard count == parts.count else { return false }
      value = value[..<dash]
    }
    let joined = parts.reduce(into: Data()) { $0 += Data(base64Encoded: $1.sha256 ?? "") ?? Data() }
    return String(value) == Data(SHA256.hash(data: joined)).base64EncodedString()
  }

  /// "crc32c=n03x6A==,md5=iB94…OQ==", as Google states its checksums.
  static func googleHash(_ text: String) -> [String: Data] {
    var result: [String: Data] = [:]
    for pair in text.split(separator: ",") {
      let parts = pair.trimmingCharacters(in: .whitespaces).split(separator: "=", maxSplits: 1)
      guard parts.count == 2, let value = Data(base64Encoded: String(parts[1])) else { continue }
      result[parts[0].lowercased()] = value
    }
    return result
  }

  private static func escapeXML(_ text: String) -> String {
    text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
  }

  /// Cancels parts left over from when the app quit in the middle of uploading the same file.
  private func cancelUnfinishedUploads(of key: String) async {
    guard let answer = try? await send("GET", key: "", query: ["uploads": "", "prefix": key], attempts: 1) else { return }
    for upload in XMLElement.parse(answer.data)?.all("Upload") ?? [] where upload.text("Key") == key {
      if let id = upload.text("UploadId") { _ = try? await send("DELETE", key: key, query: ["uploadId": id], attempts: 1) }
    }
  }

  // MARK: Requests

  /// Every page of a listing, a thousand names at a time, or until more than `most` names came.
  private func pages(prefix: String, delimiter: String?, most: Int = .max, _ each: (XMLElement) -> Void) async throws {
    var token: String?, count = 0
    repeat {
      var query = ["list-type": "2", "prefix": prefix]
      query["delimiter"] = delimiter
      query["continuation-token"] = token
      let answer = try await send("GET", key: "", query: query)
      guard let page = XMLElement.parse(answer.data) else { throw CloudError.busy }
      each(page)
      count += page.all("Contents").count + page.all("CommonPrefixes").count
      let next = page.text("IsTruncated") == "true" ? page.text("NextContinuationToken") : nil
      // A service that answers with the same page again would never get to the end.
      guard next != token, count <= most else { return }
      token = next
    } while token != nil
  }

  /// Sends a request that uses something not every service of this kind has. If the service refuses it for that, it's
  /// noted, `adapt` makes up for what's missing, and the request goes again without it.
  private func sendTrying(
    _ features: Set<Feature>, _ method: String, key: String, query: [String: String] = [:], headers: [String: String], body: Data?,
    md5: Data? = nil, attempts: Int = 3, progress: (@Sendable (Int64) -> Void)? = nil, adapt: (Set<Feature>) async throws -> Void = { _ in }
  ) async throws -> HTTPClient.Response {
    let refused = Flag()
    do {
      return try await send(
        method, key: key, query: query, headers: headers, body: body, md5: md5, attempts: attempts, progress: progress,
        refused: features.isEmpty ? nil : refused)
    } catch where refused.isSet {
      flavor.withLock { known in
        if features.contains(.checksums) { known.hasChecksums = false }
        if features.contains(.condition) {
          known.hasCondition = false
          known.hasGenerationMatch = false
        }
      }
      try await adapt(features)
      let dropped = features.reduce(into: Set<String>()) { $0.formUnion($1.headers) }
      return try await send(
        method, key: key, query: query, headers: headers.filter { !dropped.contains($0.key) }, body: body, md5: md5, attempts: attempts,
        progress: progress)
    }
  }

  @discardableResult
  func send(
    _ method: String, key: String, query: [String: String] = [:], headers: [String: String] = [:], body: Data? = nil, md5: Data? = nil,
    attempts: Int = 3, progress: (@Sendable (Int64) -> Void)? = nil, refused: Flag? = nil
  ) async throws -> HTTPClient.Response {
    let endpoint = try await endpoint.find()
    var headers = headers
    // Lets the service notice if anything was damaged on the way.
    if let body, !body.isEmpty { headers["content-md5"] = (md5 ?? Data(Insecure.MD5.hash(data: body))).base64EncodedString() }
    let final = headers
    return try await HTTPClient.send(attempts: attempts, body: body, progress: progress) { response in
      guard !response.http.isSuccess else { return nil }
      let answer = XMLElement.parse(response.data)
      if let refused, Self.isRefusal(answer, status: response.http.statusCode) { refused.set() }
      return self.problem(answer, status: response.http.statusCode, http: response.http, key: key)
    } request: {
      try S3Signer(keyID: self.keyID, secret: self.secret, region: endpoint.region)
        .request(method, endpoint: endpoint.url, path: key.isEmpty ? self.bucket : self.bucket + "/" + key, query: query, headers: final)
    }
  }

  /// Whether a service refuses a request for a header it doesn't know, rather than for what's in it.
  private static func isRefusal(_ answer: XMLElement?, status: Int) -> Bool {
    let code = answer?.text("Code") ?? "", message = (answer?.text("Message") ?? "").lowercased()
    if status == 501 || code == "NotImplemented" { return true }
    guard status == 400, ["InvalidArgument", "InvalidRequest", "InvalidHeader", "UnsupportedHeader"].contains(code) || message.contains("unsupported header")
    else { return false }
    return message.contains("checksum") || message.contains("header") || message.contains("if-none-match") || message.contains("condition")
  }

  func problem(_ answer: XMLElement?, status: Int, http: HTTPURLResponse, key: String) -> CloudError {
    let message = answer?.text("Message") ?? ""
    switch answer?.text("Code") ?? "" {
    case "InvalidAccessKeyId", "SignatureDoesNotMatch", "InvalidToken", "ExpiredToken", "InvalidSecurity", "NotSignedUp", "Unauthorized":
      return .invalidCredentials
    case "NoSuchBucket", "InvalidBucketName": return .bucketNotFound(bucket)
    case "NoSuchKey", "NoSuchUpload", "InvalidPart": return .notFound(CloudPath.name(key))
    case "PermanentRedirect", "TemporaryRedirect", "AuthorizationHeaderMalformed", "IllegalLocationConstraintException":
      return .wrongRegion(http.value(forHTTPHeaderField: "x-amz-bucket-region") ?? answer?.text("Region"))
    case "RequestTimeTooSkewed", "RequestExpired": return .wrongClock
    case "QuotaExceeded", "ServiceQuotaExceeded", "InsufficientStorage", "StorageCapExceeded": return .storageFull
    case "EntityTooLarge": return .fileTooLarge
    // Something has the name now, which the condition kept from being replaced.
    case "PreconditionFailed": return .alreadyExists(CloudPath.name(key))
    // Bytes damaged on the way, or two requests for the same name at once: both pass when they're sent again.
    case "BadDigest", "XAmzContentChecksumMismatch", "ConditionalRequestConflict": return .busy
    // Backblaze says this when a spending cap was reached.
    case "AccessDenied" where message.localizedCaseInsensitiveContains("cap exceeded"): return .storageFull
    case "InternalError", "SlowDown", "ServiceUnavailable": return .busy
    default: break
    }
    switch status {
    case 301, 307: return .wrongRegion(http.value(forHTTPHeaderField: "x-amz-bucket-region"))
    case 401: return .invalidCredentials
    case 403: return .accessDenied
    case 404: return key.isEmpty ? .bucketNotFound(bucket) : .notFound(CloudPath.name(key))
    case 412: return .alreadyExists(CloudPath.name(key))
    default: return .server(message.isEmpty ? HTTPURLResponse.localizedString(forStatusCode: status) : message)
    }
  }

  private static func date(_ text: String) -> Date? {
    try? Date(text, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: text.contains(".")))
  }
}

// MARK: Parts that the system sends

extension S3Drive {
  /// As long as S3 lets a presigned request last.
  static let preparedLifetime: TimeInterval = 7 * 24 * 60 * 60

  /// A part as a presigned request: the signature is in its address, and the headers it signs go along as they are.
  fileprivate func prepare(_ path: String, _ id: String, _ part: PreparedPart, checksums: Switch) async throws -> PreparedRequest {
    guard let md5 = part.sums[.md5] else { throw CloudError.busy }
    let endpoint = try await endpoint.find()
    var headers = ["content-md5": md5.base64EncodedString()]
    // An upload that was begun with checksums needs them for every part.
    if checksums.isOn, let sha = part.sums[.sha256] { headers["x-amz-checksum-sha256"] = sha.base64EncodedString() }
    let lifetime = Self.preparedLifetime
    let request = try S3Signer(keyID: keyID, secret: secret, region: endpoint.region).presigned(
      "PUT", endpoint: endpoint.url, path: bucket + "/" + path, query: ["partNumber": "\(part.index + 1)", "uploadId": id], headers: headers,
      lifetime: lifetime)
    return try PreparedRequest(request, expires: .now + lifetime - 60)
  }

  /// What the service's answer to such a part means, judged as `sendPart` judges it.
  fileprivate func accept(_ path: String, _ part: PreparedPart, _ answer: HTTPClient.Response, checksums: Switch) throws -> PartRecord {
    guard answer.http.isSuccess else { throw problem(XMLElement.parse(answer.data), status: answer.http.statusCode, http: answer.http, key: path) }
    guard let tag = answer.http.value(forHTTPHeaderField: "ETag"), let md5 = part.sums[.md5] else { throw CloudError.busy }
    let sha = checksums.isOn ? part.sums[.sha256] : nil
    let stated = answer.http.value(forHTTPHeaderField: "x-amz-checksum-sha256")
    let isSameSum: Bool? = sha.flatMap { sha in stated.map { $0 == sha.base64EncodedString() } }
    let isSameTag: Bool? = Self.isMD5Tag(tag) ? Self.normalized(tag) == md5.hexString : nil
    // The service got it differently. Something on the way changed it, so it goes again.
    if isSameSum == false || (currentFlavor.tagsAreMD5 && isSameTag == false) { throw CloudError.busy }
    return PartRecord(
      tag: tag, md5: md5.hexString, sha256: sha?.base64EncodedString(), size: Int64(part.size), isConfirmed: isSameSum == true || isSameTag == true)
  }
}

/// Whether one upload still uses something, which can be turned off once for good.
final class Switch: Sendable {
  private let value: Atomic<Bool>
  init(_ isOn: Bool) { value = Atomic(isOn) }
  var isOn: Bool { value.load(ordering: .relaxed) }
  func turnOff() { value.store(false, ordering: .relaxed) }
}

/// Where a bucket's service is. Backblaze only says so after checking the key.
actor EndpointFinder {
  private var known: S3Drive.Endpoint?
  private let keyID: String
  private let key: String

  init(url: URL, region: String) {
    known = S3Drive.Endpoint(url: url, region: region)
    keyID = ""
    key = ""
  }

  init(host: String, region: String) {
    // An address that makes no sense leads to a host that doesn't exist, which has its own error.
    self.init(url: URL(string: "https://\(CloudPath.escape(host))") ?? URL(string: "https://invalid.invalid")!, region: region)
  }

  init(backblaze keyID: String, key: String) {
    self.keyID = keyID
    self.key = key
  }

  func find() async throws -> S3Drive.Endpoint {
    if let known { return known }
    // The master key's ID is the account's, 12 characters. Those of application keys are 25.
    if keyID.count == 12 { throw CloudError.masterKey }
    let credentials = Data("\(keyID):\(key)".utf8).base64EncodedString()
    let answer = try await HTTPClient.send { response in
      switch response.http.statusCode {
      case 200: nil
      case 401: .invalidCredentials
      case 403: .storageFull
      default: .server(HTTPURLResponse.localizedString(forStatusCode: response.http.statusCode))
      }
    } request: {
      var request = URLRequest(url: URL(string: "https://api.backblazeb2.com/b2api/v3/b2_authorize_account")!)
      request.setValue("Basic \(credentials)", forHTTPHeaderField: "Authorization")
      return request
    }
    struct Account: Decodable {
      struct Info: Decodable { var storageApi: Storage }
      struct Storage: Decodable { var s3ApiUrl: URL }
      var apiInfo: Info
    }
    guard let url = try? JSONDecoder().decode(Account.self, from: answer.data).apiInfo.storageApi.s3ApiUrl,
      let region = url.host()?.split(separator: ".").dropFirst().first
    else { throw CloudError.busy }
    let endpoint = S3Drive.Endpoint(url: url, region: String(region))
    known = endpoint
    return endpoint
  }
}

/// AWS Signature Version 4: proves who's asking without ever sending the secret key.
struct S3Signer: Sendable {
  var keyID: String
  var secret: String
  var region: String

  func request(
    _ method: String, endpoint: URL, path: String, query: [String: String] = [:], headers: [String: String] = [:],
    payloadHash: String = "UNSIGNED-PAYLOAD", date: Date = .now
  ) throws -> URLRequest {
    let time = date.formatted(Self.time), day = String(time.prefix(8))
    let uri = "/" + CloudPath.escape(path)
    let queryString = query.map { (CloudPath.escape($0.key, keepingSlashes: false), CloudPath.escape($0.value, keepingSlashes: false)) }
      .sorted { $0.0 < $1.0 }.map { "\($0.0)=\($0.1)" }.joined(separator: "&")
    guard let host = endpoint.host(), let url = URL(string: "\(endpoint.scheme ?? "https")://\(host)\(endpoint.port.map { ":\($0)" } ?? "")\(uri)\(queryString.isEmpty ? "" : "?" + queryString)")
    else { throw CloudError.invalidName }
    var signed = headers
    signed["host"] = host + (endpoint.port.map { ":\($0)" } ?? "")
    signed["x-amz-date"] = time
    signed["x-amz-content-sha256"] = payloadHash
    let sorted = signed.sorted { $0.key < $1.key }
    let names = sorted.map(\.key).joined(separator: ";")
    let canonical = [method, uri, queryString, sorted.map { "\($0.key):\($0.value)\n" }.joined(), names, payloadHash].joined(separator: "\n")
    let scope = "\(day)/\(region)/s3/aws4_request"
    let toSign = ["AWS4-HMAC-SHA256", time, scope, Self.hex(SHA256.hash(data: Data(canonical.utf8)))].joined(separator: "\n")
    let key = [day, region, "s3", "aws4_request"].reduce(Data("AWS4\(secret)".utf8)) { Self.mac($1, $0) }
    var request = URLRequest(url: url)
    request.httpMethod = method
    for (name, value) in signed where name != "host" { request.setValue(value, forHTTPHeaderField: name) }
    request.setValue(
      "AWS4-HMAC-SHA256 Credential=\(keyID)/\(scope),SignedHeaders=\(names),Signature=\(Self.hex(Self.mac(toSign, key)))",
      forHTTPHeaderField: "Authorization")
    return request
  }

  /// A request whose signature is in its address, for whoever sends it later: valid for `lifetime` seconds, at most a week,
  /// with the headers it signs, which have to go along exactly as they are.
  func presigned(
    _ method: String, endpoint: URL, path: String, query: [String: String] = [:], headers: [String: String] = [:], lifetime: TimeInterval,
    date: Date = .now
  ) throws -> URLRequest {
    let time = date.formatted(Self.time), day = String(time.prefix(8))
    let scope = "\(day)/\(region)/s3/aws4_request"
    guard let host = endpoint.host() else { throw CloudError.invalidName }
    let authority = host + (endpoint.port.map { ":\($0)" } ?? "")
    var signed: [String: String] = [:]
    for (name, value) in headers { signed[name.lowercased()] = value.trimmingCharacters(in: .whitespaces) }
    signed["host"] = authority
    let sorted = signed.sorted { $0.key < $1.key }
    let names = sorted.map(\.key).joined(separator: ";")
    var all = query
    all["X-Amz-Algorithm"] = "AWS4-HMAC-SHA256"
    all["X-Amz-Credential"] = "\(keyID)/\(scope)"
    all["X-Amz-Date"] = time
    all["X-Amz-Expires"] = String(Int(min(max(lifetime, 1), 604_800)))
    all["X-Amz-SignedHeaders"] = names
    let uri = "/" + CloudPath.escape(path)
    let queryString = all.map { (CloudPath.escape($0.key, keepingSlashes: false), CloudPath.escape($0.value, keepingSlashes: false)) }
      .sorted { $0.0 < $1.0 }.map { "\($0.0)=\($0.1)" }.joined(separator: "&")
    let canonical = [method, uri, queryString, sorted.map { "\($0.key):\($0.value)\n" }.joined(), names, "UNSIGNED-PAYLOAD"].joined(separator: "\n")
    let toSign = ["AWS4-HMAC-SHA256", time, scope, Self.hex(SHA256.hash(data: Data(canonical.utf8)))].joined(separator: "\n")
    let key = [day, region, "s3", "aws4_request"].reduce(Data("AWS4\(secret)".utf8)) { Self.mac($1, $0) }
    let signature = Self.hex(Self.mac(toSign, key))
    guard let url = URL(string: "\(endpoint.scheme ?? "https")://\(authority)\(uri)?\(queryString)&X-Amz-Signature=\(signature)") else {
      throw CloudError.invalidName
    }
    var request = URLRequest(url: url)
    request.httpMethod = method
    for (name, value) in signed where name != "host" { request.setValue(value, forHTTPHeaderField: name) }
    return request
  }

  private static func mac(_ text: String, _ key: Data) -> Data {
    Data(HMAC<SHA256>.authenticationCode(for: Data(text.utf8), using: SymmetricKey(data: key)))
  }
  private static func hex(_ bytes: some Sequence<UInt8>) -> String { bytes.map { String(format: "%02x", $0) }.joined() }
  private static let time = Date.VerbatimFormatStyle(
    format: "\(year: .padded(4))\(month: .twoDigits)\(day: .twoDigits)T\(hour: .twoDigits(clock: .twentyFourHour, hourCycle: .zeroBased))\(minute: .twoDigits)\(second: .twoDigits)Z",
    locale: Locale(identifier: "en_US_POSIX"), timeZone: .gmt, calendar: Calendar(identifier: .gregorian))
}
