#if os(Android) || os(Linux)
import Crypto
import CryptoExtras
#else
import CryptoKit
#endif
import Foundation

/// Azure Blob Storage, with a storage account's name and one of its access keys.
final class AzureDrive: CloudDrive {
  // Internal for what the browser does (AzureDrive+Manage.swift).
  let account: String
  let key: Data?
  let container: String
  /// "https://name.blob.core.windows.net", or an emulator's address with the account's name in its path.
  let endpoint: String
  private let partSize: Int64
  /// The connection, whose unfinished uploads Swirl notes.
  let owner: UUID
  /// How many blocks go at once, for all files together.
  let pace = PartPace(most: 8)

  init(_ account: CloudAccount, endpoint: String? = nil, partSize: Int64 = 8 * 1024 * 1024) {
    self.account = account[.accountName].lowercased()
    key = Data(base64Encoded: account[.secretKey])
    container = account[.bucket]
    self.endpoint = endpoint ?? "https://\(CloudPath.escape(self.account)).blob.core.windows.net"
    self.partSize = partSize
    owner = account.id
  }

  func list(_ folder: String) async throws -> [CloudItem] {
    let prefix = folder.isEmpty ? "" : folder + "/"
    var folders = Set<String>()
    var files: [CloudItem] = []
    try await pages(prefix: prefix, delimiter: "/", most: CloudWalk.most) { page in
      // Only what's right inside the folder, with names that work everywhere: paths are made of them, also on this device.
      for group in page.all("BlobPrefix") {
        guard let name = group.text("Name"), name.hasPrefix(prefix), name.hasSuffix("/"), CloudPath.isValidName(String(name.dropFirst(prefix.count).dropLast()))
        else { continue }
        folders.insert(String(name.dropLast()))
      }
      for blob in page.all("Blob") {
        guard let name = blob.text("Name"), name.hasPrefix(prefix), CloudPath.isValidName(String(name.dropFirst(prefix.count))) else { continue }
        // Other apps mark a folder with an empty file of the same name.
        if blob.text("Metadata/hdi_isfolder") == "true" {
          folders.insert(name)
          continue
        }
        files.append(
          CloudItem(
            path: name, isFolder: false, size: blob.text("Properties/Content-Length").flatMap(Int64.init),
            modified: blob.text("Properties/Last-Modified").flatMap(Self.date)))
      }
    }
    return folders.map { CloudItem(path: $0, isFolder: true) } + files
  }

  func createFolder(_ path: String) async throws {
    try await send("PUT", path + "/", headers: ["x-ms-blob-type": "BlockBlob", "x-ms-meta-hdi_isfolder": "true"], body: Data())
  }

  func delete(_ item: CloudItem) async throws {
    guard item.isFolder else {
      try await send("DELETE", item.path)
      return
    }
    var names: [String] = []
    try await pages(prefix: item.path + "/", delimiter: nil) { names += $0.all("Blob").compactMap { $0.text("Name") } }
    // Real folders, in accounts that have them, can only be deleted once they're empty.
    let depth = Dictionary(grouping: names) { $0.split(separator: "/").count }
    for level in depth.keys.sorted(by: >) { try await forEachConcurrently(depth[level] ?? []) { try await self.deleteIfThere($0) } }
    try await deleteIfThere(item.path)
  }

  private func deleteIfThere(_ path: String) async throws {
    do { try await send("DELETE", path) } catch CloudError.notFound {}
  }

  func read(_ item: CloudItem, range: Range<Int64>) async throws -> Data { try await readVersioned(item, range: range).data }

  /// With the ETag and the time of the last change Azure sends with every part.
  func readVersioned(_ item: CloudItem, range: Range<Int64>) async throws -> CloudBytes {
    guard let key else { throw CloudError.invalidCredentials }
    return try await HTTPClient.readPart(range) { response in
      response.http.isSuccess ? nil : self.problem(response, item.path)
    } request: {
      try self.request(
        "GET", item.path, query: [:], headers: ["x-ms-range": "bytes=\(range.lowerBound)-\(range.upperBound - 1)"], body: nil, md5: nil,
        isNew: false, key: key)
    }
  }

  func write(
    to path: String, size: Int64?, resuming checkpoint: CloudCheckpoint?, progress: @escaping @Sendable (Int64) -> Void
  ) async throws -> any CloudWriter {
    var service = PartService(path: path, size: size, partSize: S3Drive.partSize(for: size, smallest: partSize, atMost: 50_000)) { path, body, sums, sent in
      // Only if nothing has the name, which Azure checks as it saves the blob.
      try await self.send("PUT", path, headers: ["x-ms-blob-type": "BlockBlob"], body: body, md5: sums[.md5], isNew: true, attempts: 5, progress: sent)
    } begin: {
      UUID().uuidString
    } part: { id, part, sent in
      try await self.sendBlock(path, id, part, sent: sent)
    } complete: { _, blocks, sums in
      let list = "<BlockList>" + blocks.map { "<Latest>\($0.tag)</Latest>" }.joined() + "</BlockList>"
      // Azure checked each block as it arrived. The blob keeps the MD5 of all of it for whoever reads it later.
      let headers = sums[.md5].map { ["x-ms-blob-content-md5": $0.base64EncodedString()] } ?? [:]
      let done = try await self.send("PUT", path, query: ["comp": "blocklist"], headers: headers, body: Data(list.utf8), isNew: true, attempts: 5)
      return (path: path, answer: .some(done))
    } abort: { id in
      // Azure would keep the blocks, and charge for them, for a week.
      try? await self.discard(UnfinishedUpload(kind: .azure, token: id, path: path))
    } check: { arrival in
      try await self.check(arrival)
    }
    service.partSums = [.md5]
    service.fileSums = [.md5]
    service.rename = { try await self.freeName(like: $0) }
    service.pace = pace
    service.atOnce = pace.most
    service.ledger = .init(owner: owner, kind: .azure)
    // Blocks that the system sends go with a signature of their own in the address, which needs no key.
    service.prepare = { id, part in try self.prepareBlock(path, id, part) }
    service.accept = { id, part, answer in try self.acceptBlock(path, id, part, answer) }
    return try await PartWriter.make(service, resuming: checkpoint, progress: progress)
  }

  /// The name of a block in Azure's list: the same for the system's way and Swirl's own, and as long for every block.
  private static func blockID(_ upload: String, _ index: Int) -> String {
    Data("\(upload)-\(String(format: "%08d", index))".utf8).base64EncodedString()
  }

  /// A block as a request with a shared access signature that only lets it write this blob, for a week.
  private func prepareBlock(_ path: String, _ id: String, _ part: PreparedPart) throws -> PreparedRequest {
    guard let key else { throw CloudError.invalidCredentials }
    guard let md5 = part.sums[.md5] else { throw CloudError.busy }
    let expires = Date.now + S3Drive.preparedLifetime
    var query = ["comp": "block", "blockid": Self.blockID(id, part.index)]
    for (name, value) in Self.signature(for: account, container: container, blob: path, expires: expires, isSecure: endpoint.hasPrefix("https:"), key: key) {
      query[name] = value
    }
    let location = "/" + CloudPath.escape(container + "/" + path)
    let queryString = query.sorted { $0.key < $1.key }
      .map { "\(CloudPath.escape($0.key, keepingSlashes: false))=\(CloudPath.escape($0.value, keepingSlashes: false))" }.joined(separator: "&")
    guard let url = URL(string: endpoint + location + "?" + queryString) else { throw CloudError.invalidName }
    // Azure compares the MD5 that goes along, as for Swirl's own blocks.
    return PreparedRequest(url: url, method: "PUT", headers: ["Content-MD5": md5.base64EncodedString()], expires: expires - 60)
  }

  /// A service SAS for one blob, from "Create a service SAS" in Azure's documentation, version 2020-12-06 and later.
  static func signature(for account: String, container: String, blob: String, expires: Date, isSecure: Bool, key: Data) -> [String: String] {
    let version = "2023-11-03", permissions = "w"
    // Such as "2026-01-02T03:04:05Z".
    let expiry = expires.formatted(.iso8601)
    let scheme = isSecure ? "https" : ""
    let resource = "/blob/\(account)/\(container)/\(blob)"
    let toSign = [permissions, "", expiry, resource, "", "", scheme, version, "b", "", "", "", "", "", "", ""].joined(separator: "\n")
    let sig = Data(HMAC<SHA256>.authenticationCode(for: Data(toSign.utf8), using: SymmetricKey(data: key))).base64EncodedString()
    var query = ["sv": version, "sr": "b", "sp": permissions, "se": expiry, "sig": sig]
    if isSecure { query["spr"] = scheme }
    return query
  }

  /// What Azure's answer to such a block means, judged as `sendBlock` judges it.
  private func acceptBlock(_ path: String, _ id: String, _ part: PreparedPart, _ answer: HTTPClient.Response) throws -> PartRecord {
    guard answer.http.isSuccess else { throw problem(answer, path) }
    guard let md5 = part.sums[.md5] else { throw CloudError.busy }
    let stated = answer.http.value(forHTTPHeaderField: "Content-MD5").flatMap { Data(base64Encoded: $0) }
    // Azure got it differently. Something on the way changed it, so it goes again.
    if let stated, stated != md5 { throw CloudError.busy }
    return PartRecord(tag: Self.blockID(id, part.index), md5: md5.hexString, size: Int64(part.size), isConfirmed: stated == md5)
  }

  private func sendBlock(_ path: String, _ id: String, _ part: PartService.Part, sent: @escaping @Sendable (Int64) -> Void) async throws -> PartRecord {
    let block = Self.blockID(id, part.index)
    let md5 = part.sums[.md5] ?? Data(Insecure.MD5.hash(data: part.data))
    // Azure compares the MD5 that goes along and answers with its own. A block it got differently is sent again.
    for attempt in 1...3 {
      let answer = try await send("PUT", path, query: ["comp": "block", "blockid": block], body: part.data, md5: md5, attempts: 6, progress: sent)
      let stated = answer.http.value(forHTTPHeaderField: "Content-MD5").flatMap { Data(base64Encoded: $0) }
      if let stated, stated != md5 {
        if attempt < 3 { continue }
        throw CloudError.damaged(CloudPath.name(path))
      }
      return PartRecord(tag: block, md5: md5.hexString, size: Int64(part.data.count), isConfirmed: stated == md5)
    }
    throw CloudError.busy
  }

  /// Compares what arrived with what was sent, with the blob's properties.
  private func check(_ arrival: PartService.Arrival) async throws -> CloudVerification {
    let name = CloudPath.name(arrival.path)
    let head: HTTPClient.Response
    do { head = try await send("HEAD", arrival.path) } catch CloudError.notFound { throw CloudError.damaged(name) }
    let size = head.http.value(forHTTPHeaderField: "Content-Length").flatMap(Int64.init)
    let ours = arrival.sums[.md5]
    // For a blob saved at once, Azure works out the MD5 itself. One put together from blocks keeps the one it was given, and
    // the answer to that only has the MD5 of the list of blocks.
    let answers: [HTTPURLResponse?] = arrival.parts == nil ? [head.http, arrival.answer?.http] : [head.http]
    let stated = answers.compactMap { $0?.value(forHTTPHeaderField: "Content-MD5").flatMap { Data(base64Encoded: $0) } }
    let sums = ours.map { ours in stated.map { $0 == ours } } ?? []
    if sums.contains(false) || size.map({ $0 != arrival.size }) == true {
      _ = try? await send("DELETE", arrival.path)
      throw CloudError.damaged(name)
    }
    guard size == arrival.size else { return .notChecked }
    if let parts = arrival.parts { return parts.allSatisfy(\.isConfirmed) ? .checked : .sizeMatches }
    return sums.isEmpty ? .sizeMatches : .checked
  }

  // MARK: Requests

  /// Every page of a listing, up to 5,000 names at a time, or until more than `most` names came.
  private func pages(prefix: String, delimiter: String?, most: Int = .max, _ each: (XMLElement) -> Void) async throws {
    var marker: String?, count = 0
    repeat {
      var query = ["restype": "container", "comp": "list", "prefix": prefix, "include": "metadata"]
      query["delimiter"] = delimiter
      query["marker"] = marker
      let answer = try await send("GET", "", query: query)
      guard let page = XMLElement.parse(answer.data) else { throw CloudError.busy }
      if let blobs = page["Blobs"] {
        each(blobs)
        count += blobs.all("Blob").count + blobs.all("BlobPrefix").count
      }
      let next = page.text("NextMarker").flatMap { $0.isEmpty ? nil : $0 }
      // A service that answers with the same page again would never get to the end.
      guard next != marker, count <= most else { return }
      marker = next
    } while marker != nil
  }

  @discardableResult
  func send(
    _ method: String, _ path: String, query: [String: String] = [:], headers: [String: String] = [:], body: Data? = nil, md5: Data? = nil,
    isNew: Bool = false, attempts: Int = 3, progress: (@Sendable (Int64) -> Void)? = nil
  ) async throws -> HTTPClient.Response {
    guard let key else { throw CloudError.invalidCredentials }
    // Worked out once, not for every try.
    let digest = body.flatMap { $0.isEmpty ? nil : md5 ?? Data(Insecure.MD5.hash(data: $0)) }
    return try await HTTPClient.send(attempts: attempts, body: body, progress: progress) { response in
      response.http.isSuccess ? nil : self.problem(response, path)
    } request: {
      try self.request(method, path, query: query, headers: headers, body: body, md5: digest, isNew: isNew, key: key)
    }
  }

  /// - Parameter isNew: Only if nothing has the name yet. Azure checks that as it saves the blob.
  private func request(
    _ method: String, _ path: String, query: [String: String], headers: [String: String], body: Data?, md5: Data?, isNew: Bool, key: Data
  ) throws -> URLRequest {
    let location = "/" + CloudPath.escape(path.isEmpty ? container : container + "/" + path)
    let queryString = query.sorted { $0.key < $1.key }
      .map { "\(CloudPath.escape($0.key, keepingSlashes: false))=\(CloudPath.escape($0.value, keepingSlashes: false))" }.joined(separator: "&")
    guard let url = URL(string: endpoint + location + (queryString.isEmpty ? "" : "?" + queryString)) else { throw CloudError.invalidName }
    var headers = headers
    headers["x-ms-date"] = Self.httpDate.string(from: .now)
    headers["x-ms-version"] = "2023-11-03"
    let type = body == nil ? "" : "application/octet-stream"
    let md5 = md5?.base64EncodedString() ?? ""
    let length = body.map(\.count).flatMap { $0 == 0 ? nil : String($0) } ?? ""
    let condition = isNew ? "*" : ""
    let canonicalHeaders = headers.sorted { $0.key < $1.key }.map { "\($0.key):\($0.value)" }.joined(separator: "\n")
    let resource = "/\(account)\(url.path(percentEncoded: true))" + query.sorted { $0.key < $1.key }.map { "\n\($0.key):\($0.value)" }.joined()
    let toSign = [method, "", "", length, md5, type, "", "", "", condition, "", "", canonicalHeaders, resource].joined(separator: "\n")
    let signature = Data(HMAC<SHA256>.authenticationCode(for: Data(toSign.utf8), using: SymmetricKey(data: key))).base64EncodedString()
    var request = URLRequest(url: url)
    request.httpMethod = method
    for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
    if !type.isEmpty { request.setValue(type, forHTTPHeaderField: "Content-Type") }
    if !md5.isEmpty { request.setValue(md5, forHTTPHeaderField: "Content-MD5") }
    if isNew { request.setValue(condition, forHTTPHeaderField: "If-None-Match") }
    request.setValue("SharedKey \(account):\(signature)", forHTTPHeaderField: "Authorization")
    return request
  }

  private func problem(_ response: HTTPClient.Response, _ path: String) -> CloudError {
    let answer = XMLElement.parse(response.data)
    switch response.http.value(forHTTPHeaderField: "x-ms-error-code") ?? answer?.text("Code") ?? "" {
    case "AuthenticationFailed":
      return answer?.text("AuthenticationErrorDetail")?.contains("Request date header too old") == true ? .wrongClock : .invalidCredentials
    case "InvalidAuthenticationInfo", "AccountIsDisabled": return .invalidCredentials
    case "ContainerNotFound": return .bucketNotFound(container)
    case "InvalidResourceName": return path.isEmpty ? .bucketNotFound(container) : .invalidName
    // The last one means that parts of a file are gone: it keeps them for a week.
    case "BlobNotFound", "ResourceNotFound", "PathNotFound", "InvalidBlockList": return .notFound(CloudPath.name(path))
    // Something has the name now, which the condition kept from being replaced.
    case "BlobAlreadyExists", "ConditionNotMet": return .alreadyExists(CloudPath.name(path))
    // Damaged on the way. It passes when it's sent again.
    case "Md5Mismatch", "Crc64Mismatch": return .busy
    case "RequestBodyTooLarge", "BlockCountExceedsLimit": return .fileTooLarge
    case "InsufficientAccountPermissions", "AuthorizationFailure", "AuthorizationPermissionMismatch", "KeyBasedAuthenticationNotPermitted":
      return .accessDenied
    default: break
    }
    switch response.http.statusCode {
    case 401: return .invalidCredentials
    case 403: return .accessDenied
    case 404: return path.isEmpty ? .bucketNotFound(container) : .notFound(CloudPath.name(path))
    case 412: return .alreadyExists(CloudPath.name(path))
    default:
      let message = answer?.text("Message")?.split(whereSeparator: \.isNewline).first.map(String.init)
      return .server(message ?? HTTPURLResponse.localizedString(forStatusCode: response.http.statusCode))
    }
  }

  private static let httpDate: DateFormatter = {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.timeZone = .gmt
    formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
    return formatter
  }()
  private static func date(_ text: String) -> Date? { httpDate.date(from: text) }
}
