import CryptoKit
import Foundation
import Synchronization
@testable import CloudStorage

/// Answers requests inside the test, without a network. Each service checks what it's sent the way its
/// documentation describes, keeps files in memory, and states what it keeps the way it does. Its `faults` make it do what
/// a faulty service would.
final class SimulatedServices: URLProtocol {
  struct Call {
    var method: String
    var url: URL
    var headers: [String: String]
    var body: Data
    /// Decoded, without the first "/".
    var path: String { String(url.path(percentEncoded: false).dropFirst()) }
    var query: [String: String] {
      Dictionary(
        (URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []).map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { $1 })
    }
    subscript(header: String) -> String { headers.first { $0.key.lowercased() == header.lowercased() }?.value ?? "" }
    var form: [String: String] {
      Dictionary(
        String(decoding: body, as: UTF8.self).split(separator: "&").map {
          let pair = $0.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
          return (String(pair[0]), String(pair[1]).removingPercentEncoding ?? "")
        }, uniquingKeysWith: { $1 })
    }
  }
  struct Answer: Sendable {
    var status = 200
    var body = Data()
    var headers: [String: String] = [:]
    /// How many seconds it takes to arrive. Other requests are answered meanwhile.
    var delay = 0.0
    /// Holds it back until it's opened.
    var gate: Gate?

    /// What was asked for was done, but the connection broke before the answer arrived.
    static var lost: Answer { Answer(status: -1) }
    static func json(_ value: Any, _ status: Int = 200) -> Answer {
      Answer(status: status, body: (try? JSONSerialization.data(withJSONObject: value)) ?? Data())
    }
    static func xml(_ text: String, _ status: Int = 200) -> Answer { Answer(status: status, body: Data(text.utf8)) }
    /// A file, or the part of it that was asked for.
    static func file(_ data: Data, _ range: String) -> Answer {
      guard let match = range.wholeMatch(of: /bytes=(\d+)-(\d+)/), let start = Int(match.1), let end = Int(match.2) else { return Answer(body: data) }
      return Answer(status: 206, body: Data(data.dropFirst(start).prefix(end - start + 1)))
    }
  }
  protocol Service: Sendable { func answer(_ call: Call) -> Answer }

  private static let services = Mutex<[String: any Service]>([:])
  /// How many of a server's next requests fail before they work again, as happens on real networks. Each server has its own,
  /// as tests of others run at the same time.
  static let hiccups = Mutex<[String: Int]>([:])
  private let isStopped = Mutex(false)

  /// The way of cloud traffic while services are simulated: the shared route, which goes direct, and sessions that hand
  /// every request to this class instead of the network.
  static let way = HTTPClient.makeWay { $0.protocolClasses = [SimulatedServices.self] }

  static func add(_ service: any Service, at host: String) {
    services.withLock { $0[host] = service }
    HTTPClient.way = way
  }

  override class func canInit(with request: URLRequest) -> Bool { true }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
  override func stopLoading() { isStopped.withLock { $0 = true } }
  override func startLoading() {
    guard let url = request.url, let service = Self.services.withLock({ $0[url.host() ?? ""] }) else {
      client?.urlProtocol(self, didFailWithError: URLError(.cannotFindHost, userInfo: [NSURLErrorFailingURLErrorKey: request.url as Any]))
      return
    }
    var body = request.httpBody ?? Data()
    if let stream = request.httpBodyStream {
      stream.open()
      var buffer = [UInt8](repeating: 0, count: 65_536)
      while case let count = stream.read(&buffer, maxLength: buffer.count), count > 0 { body.append(contentsOf: buffer[..<count]) }
      stream.close()
    }
    let fails = Self.hiccups.withLock { hiccups in
      guard let host = url.host(), let left = hiccups[host], left > 0 else { return false }
      hiccups[host] = left - 1
      return true
    }
    if fails {
      client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
      return
    }
    deliver(service.answer(Call(method: request.httpMethod ?? "GET", url: url, headers: request.allHTTPHeaderFields ?? [:], body: body)), url: url)
  }

  private func deliver(_ answer: Answer, url: URL, waited: Double = 0) {
    guard !isStopped.withLock({ $0 }) else { return }
    // Comes back a little later on the same thread, which answers other requests meanwhile. A gate that's never opened
    // gives up after a minute.
    if waited < 60, waited < answer.delay || answer.gate.map({ !$0.isOpen }) == true {
      nonisolated(unsafe) let loading = self
      RunLoop.current.add(Timer(timeInterval: 0.01, repeats: false) { _ in loading.deliver(answer, url: url, waited: waited + 0.01) }, forMode: .common)
      return
    }
    guard answer.status >= 0 else {
      client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
      return
    }
    let response = HTTPURLResponse(url: url, statusCode: answer.status, httpVersion: "HTTP/1.1", headerFields: answer.headers)!
    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    client?.urlProtocol(self, didLoad: answer.body)
    client?.urlProtocolDidFinishLoading(self)
  }
}

/// Holds answers back until it's opened.
final class Gate: Sendable {
  private let state = Mutex(false)
  var isOpen: Bool { state.withLock { $0 } }
  func open() { state.withLock { $0 = true } }
}

/// What a simulated service does wrong, or slowly, from now on.
final class Faults: Sendable {
  enum Kind: Sendable, Equatable {
    /// Keeps one byte of a part, or of a file sent at once, other than it was sent.
    case changesByte
    /// Leaves out the second part when it puts a file together.
    case losesPart
    /// Keeps all but the end of a file.
    case cutsFile
    /// Does what it's asked to with a part, but its answer gets lost on the way.
    case losesAnswer
    /// Refuses to take what's sent.
    case deniesAccess
  }
  private struct State {
    var kind: Kind?
    var times = 0
    var delay = 0.0
    var gate: Gate?
  }
  private let state = Mutex(State())

  /// It does this the next `times` times that it can.
  func set(_ kind: Kind?, times: Int = 1) {
    state.withLock {
      $0.kind = kind
      $0.times = times
    }
  }

  /// Parts are answered this many seconds after they arrived, and not before the gate is open.
  func pace(delay: Double = 0, gate: Gate? = nil) {
    state.withLock {
      $0.delay = delay
      $0.gate = gate
    }
  }

  func reset() { state.withLock { $0 = State() } }

  func happens(_ kind: Kind) -> Bool {
    state.withLock { state in
      guard state.kind == kind, state.times > 0 else { return false }
      state.times -= 1
      return true
    }
  }

  /// The answer to a part, as late as parts are answered now.
  func paced(_ answer: SimulatedServices.Answer) -> SimulatedServices.Answer {
    var answer = answer
    let (delay, gate) = state.withLock { ($0.delay, $0.gate) }
    answer.delay = delay
    answer.gate = gate
    return answer
  }

  /// A part, or a file sent at once, as the service keeps it.
  func kept(_ data: Data) -> Data {
    guard !data.isEmpty, happens(.changesByte) else { return data }
    var data = data
    data[data.startIndex + data.count / 2] ^= 0x20
    return data
  }

  /// The parts that the service puts together.
  func used<Part>(_ parts: [Part]) -> [Part] {
    guard parts.count > 2, happens(.losesPart) else { return parts }
    var parts = parts
    parts.remove(at: 1)
    return parts
  }

  /// A whole file as the service keeps it.
  func cut(_ data: Data) -> Data {
    guard data.count > 1, happens(.cutsFile) else { return data }
    return Data(data.dropLast(min(1_000, data.count / 2)))
  }
}

func base64MD5(_ data: Data) -> String { Data(Insecure.MD5.hash(data: data)).base64EncodedString() }
func hexMD5(_ data: Data) -> String { Data(Insecure.MD5.hash(data: data)).hexString }
func digestSHA256(_ data: Data) -> Data { Data(SHA256.hash(data: data)) }
private func escapeXML(_ text: String) -> String {
  text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: "\"", with: "&quot;")
}

/// Splits names the way S3 and Azure do when they're asked for one folder.
private func listing(_ names: [String], prefix: String, delimiter: String?) -> (folders: [String], files: [String]) {
  var folders = Set<String>(), files: [String] = []
  for name in names.sorted() where name.hasPrefix(prefix) {
    if let delimiter, let end = name.dropFirst(prefix.count).range(of: delimiter) { folders.insert(String(name[..<end.upperBound])) } else { files.append(name) }
  }
  return (folders.sorted(), files)
}

final class SimulatedS3: SimulatedServices.Service {
  /// What the services that speak S3 state about what they keep.
  enum Style: Sendable {
    /// ETags are MD5s, those of files in parts follow Amazon's rule, and checksums that go along are checked and kept.
    case amazon
    /// Checksums like Amazon's, but ETags that only look like MD5s.
    case cloudflare
    /// ETags of files and parts are MD5s, and `x-goog-hash` states CRC32C, and MD5 for files sent at once. Its condition is
    /// its own, and only for files sent at once.
    case google
  }
  private struct Stored {
    var data: Data
    var tag: String
    /// Base64, with the number of parts at the end for a file put together from parts.
    var sha256: String?
    var isComposite = false
  }
  private struct Part {
    var data: Data
    var tag: String
    var sha256: Data?
  }
  private struct Upload {
    var key: String
    var parts: [Int: Part] = [:]
    var hasChecksums: Bool
  }
  private struct State {
    var files: [String: Stored] = [:]
    var uploads: [String: Upload] = [:]
    /// Every version of each file, the newest first, and nil for what hides one.
    var versions: [String: [(id: String, file: Stored?)]] = [:]
    var count = 0
    mutating func save(_ key: String, _ file: Stored?) -> String {
      files[key] = file
      count += 1
      versions[key, default: []].insert(("v\(count)", file), at: 0)
      return "v\(count)"
    }
  }
  private let state = Mutex(State())
  private let host: String
  private let keepsVersions: Bool
  private let style: Style
  private let refusesChecksums: Bool
  private let refusesConditions: Bool
  let faults = Faults()
  var unfinishedUploads: Int { state.withLock { $0.uploads.count } }
  /// How much is stored, seen or not.
  var storedVersions: Int { state.withLock { $0.versions.values.reduce(0) { $0 + $1.count } } }

  /// - Parameters:
  ///   - keepsVersions: Like Backblaze, which only hides a file that's deleted by its name.
  ///   - refusesChecksums: Like Backblaze, which refuses the headers of Amazon's checksums.
  ///   - refusesConditions: Like Backblaze, which says that `If-None-Match` isn't implemented.
  init(host: String = "s3.test", keepsVersions: Bool = false, style: Style = .amazon, refusesChecksums: Bool = false, refusesConditions: Bool = false) {
    self.host = host
    self.keepsVersions = keepsVersions
    self.style = style
    self.refusesChecksums = refusesChecksums
    self.refusesConditions = refusesConditions
  }

  /// What someone else saves there meanwhile.
  func put(_ key: String, _ data: Data) {
    let file = stored(data, isChecked: false)
    state.withLock { _ = $0.save(key, file) }
  }

  func file(_ key: String) -> Data? { state.withLock { $0.files[key]?.data } }

  private func tag(_ data: Data) -> String {
    switch style {
    case .amazon, .google: hexMD5(data)
    case .cloudflare: Data(SHA256.hash(data: data).prefix(16)).hexString
    }
  }

  private func stored(_ data: Data, isChecked: Bool) -> Stored {
    Stored(data: data, tag: tag(data), sha256: isChecked ? digestSHA256(data).base64EncodedString() : nil)
  }

  /// What the service says about a file, in the answers to saving it and to HEAD.
  private func headers(_ file: Stored, version: String?, checksum: Bool, isHead: Bool) -> [String: String] {
    var headers = ["ETag": "\"\(file.tag)\""]
    if isHead { headers["Content-Length"] = "\(file.data.count)" }
    if checksum, let sha = file.sha256 { headers["x-amz-checksum-sha256"] = sha }
    if style == .google {
      var crc = CRC32(.castagnoli)
      crc.update(file.data)
      headers["x-goog-hash"] = "crc32c=\(crc.bytes.base64EncodedString())" + (file.isComposite ? "" : ",md5=\(base64MD5(file.data))")
    }
    if keepsVersions, let version { headers["x-amz-version-id"] = version }
    return headers
  }

  func answer(_ call: SimulatedServices.Call) -> SimulatedServices.Answer {
    func problem(_ code: String, _ status: Int, _ message: String? = nil) -> SimulatedServices.Answer {
      .xml("<Error><Code>\(code)</Code><Message>\(message ?? code)</Message></Error>", status)
    }
    // Signs the request again with the right key and the headers it says it signed, and expects the same result.
    let names = call["Authorization"].firstMatch(of: /SignedHeaders=([^,]+)/).map { $0.1.split(separator: ";").map(String.init) } ?? []
    var signed: [String: String] = [:]
    for name in names where !["host", "x-amz-date", "x-amz-content-sha256"].contains(name) { signed[name] = call[name] }
    let time = (try? Date(call["x-amz-date"], strategy: .iso8601.dateSeparator(.omitted).timeSeparator(.omitted))) ?? .distantPast
    let expected = try? S3Signer(keyID: "key", secret: "good", region: "auto").request(
      call.method, endpoint: URL(string: "https://\(host)")!, path: call.path, query: call.query, headers: signed, date: time)
    if let signature = call.query["X-Amz-Signature"] {
      // Presigned, for parts that the system sends: the signature is in the address, and lasts as long as it says.
      let query = call.query.filter { !$0.key.hasPrefix("X-Amz-") }
      var headers: [String: String] = [:]
      for name in (call.query["X-Amz-SignedHeaders"] ?? "").split(separator: ";").map(String.init) where name != "host" { headers[name] = call[name] }
      let date = (try? Date(call.query["X-Amz-Date"] ?? "", strategy: .iso8601.dateSeparator(.omitted).timeSeparator(.omitted))) ?? .distantPast
      let lifetime = TimeInterval(call.query["X-Amz-Expires"] ?? "") ?? 0
      let again = try? S3Signer(keyID: "key", secret: "good", region: "auto").presigned(
        call.method, endpoint: URL(string: "https://\(host)")!, path: call.path, query: query, headers: headers, lifetime: lifetime, date: date)
      let wanted = again?.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "X-Amz-Signature" }?.value }
      guard call["Authorization"].isEmpty, wanted == signature else { return problem("SignatureDoesNotMatch", 403) }
      guard date.addingTimeInterval(lifetime) > .now, lifetime <= 604_800 else { return problem("AccessDenied", 403, "Request has expired") }
    } else {
      guard abs(time.timeIntervalSinceNow) < 900 else { return problem("RequestTimeTooSkewed", 403) }
      guard expected?.value(forHTTPHeaderField: "Authorization") == call["Authorization"] else { return problem("SignatureDoesNotMatch", 403) }
    }
    if !call.body.isEmpty, call["content-md5"] != base64MD5(call.body) { return problem("BadDigest", 400) }
    let checksum = call["x-amz-checksum-sha256"]
    if refusesChecksums, !(checksum + call["x-amz-checksum-algorithm"] + call["x-amz-checksum-mode"]).isEmpty {
      return problem("InvalidArgument", 400, "Unsupported header 'x-amz-checksum-sha256' received for this API call.")
    }
    if refusesConditions, !call["if-none-match"].isEmpty {
      return problem("NotImplemented", 501, "A header you provided implies functionality that is not implemented")
    }
    if !checksum.isEmpty, checksum != digestSHA256(call.body).base64EncodedString() { return problem("XAmzContentChecksumMismatch", 400) }

    let parts = call.path.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
    guard parts[0] == "films" else { return problem("NoSuchBucket", 404) }
    let key = parts.count > 1 ? String(parts[1]) : "", query = call.query
    // Only if nothing has the name yet: Amazon's condition, and Google's.
    let isNew = call["if-none-match"] == "*" || call["x-goog-if-generation-match"] == "0"
    return state.withLock { state in
      switch call.method {
      case "GET" where key.isEmpty && query["uploads"] != nil:
        let list = state.uploads.filter { $0.value.key.hasPrefix(query["prefix"] ?? "") }
        return .xml("<R>" + list.map { "<Upload><Key>\(escapeXML($0.value.key))</Key><UploadId>\($0.key)</UploadId></Upload>" }.joined() + "</R>")
      case "GET" where key.isEmpty && query["versions"] != nil:
        guard keepsVersions else { return problem("NotImplemented", 501) }
        let rows = state.versions.filter { $0.key.hasPrefix(query["prefix"] ?? "") }.sorted { $0.key < $1.key }.flatMap { key, all in all.map { (key, $0) } }
        let marker = (query["key-marker"] ?? "", query["version-id-marker"] ?? "")
        let start = (rows.firstIndex { $0.0 == marker.0 && $0.1.id == marker.1 } ?? -1) + 1, page = rows.dropFirst(start).prefix(2)
        let more = start + 2 < rows.count
        return .xml(
          "<ListVersionsResult>" + page.map { key, version in
            let kind = version.file == nil ? "DeleteMarker" : "Version"
            return "<\(kind)><Key>\(escapeXML(key))</Key><VersionId>\(version.id)</VersionId></\(kind)>"
          }.joined() + "<IsTruncated>\(more)</IsTruncated>"
            + (more ? "<NextKeyMarker>\(escapeXML(page.last!.0))</NextKeyMarker><NextVersionIdMarker>\(page.last!.1.id)</NextVersionIdMarker>" : "")
            + "</ListVersionsResult>")
      case "GET" where key.isEmpty:
        // Two at a time, so asking for the next page is part of the test.
        let all = listing(Array(state.files.keys), prefix: query["prefix"] ?? "", delimiter: query["delimiter"])
        let rows = all.folders.map { "<CommonPrefixes><Prefix>\(escapeXML($0))</Prefix></CommonPrefixes>" }
          + all.files.map {
            "<Contents><Key>\(escapeXML($0))</Key><Size>\(state.files[$0]!.data.count)</Size><LastModified>2026-01-02T03:04:05.000Z</LastModified></Contents>"
          }
        let start = Int(query["continuation-token"] ?? "0") ?? 0, more = start + 2 < rows.count
        return .xml(
          "<ListBucketResult xmlns=\"http://s3.amazonaws.com/doc/2006-03-01/\">" + rows.dropFirst(start).prefix(2).joined()
            + "<IsTruncated>\(more)</IsTruncated>" + (more ? "<NextContinuationToken>\(start + 2)</NextContinuationToken>" : "") + "</ListBucketResult>")
      case "GET": return state.files[key].map { .file($0.data, call["range"]) } ?? problem("NoSuchKey", 404)
      case "HEAD":
        guard let file = state.files[key] else { return .init(status: 404) }
        return .init(headers: headers(file, version: state.versions[key]?.first?.id, checksum: call["x-amz-checksum-mode"] == "ENABLED", isHead: true))
      case "POST" where query["uploads"] != nil:
        state.count += 1
        let id = "id/\(state.count)+="
        state.uploads[id] = Upload(key: key, hasChecksums: !call["x-amz-checksum-algorithm"].isEmpty)
        return .xml("<R><UploadId>\(id)</UploadId></R>")
      case "PUT" where !(call["x-amz-copy-source"] + call["x-goog-copy-source"]).isEmpty:
        // CopyObject, and UploadPartCopy with a range: the original is "bucket/key", escaped.
        let source = (call["x-amz-copy-source"] + call["x-goog-copy-source"]).removingPercentEncoding ?? ""
        let from = source.split(separator: "/", maxSplits: 1)
        guard from.count == 2, from[0] == "films", let original = state.files[String(from[1])] else { return problem("NoSuchKey", 404) }
        if let id = query["uploadId"] {
          guard state.uploads[id]?.key == key, let number = Int(query["partNumber"] ?? "") else { return problem("NoSuchUpload", 404) }
          var data = original.data
          if let match = call["x-amz-copy-source-range"].wholeMatch(of: /bytes=(\d+)-(\d+)/), let start = Int(match.1), let end = Int(match.2) {
            data = Data(data.dropFirst(start).prefix(end - start + 1))
          }
          let part = Part(data: data, tag: tag(data), sha256: nil)
          state.uploads[id]?.parts[number] = part
          return .xml("<CopyPartResult><ETag>&quot;\(part.tag)&quot;</ETag></CopyPartResult>")
        }
        if isNew, state.files[key] != nil { return problem("PreconditionFailed", 412) }
        let copy = Stored(data: original.data, tag: original.tag, sha256: original.sha256, isComposite: original.isComposite)
        let version = state.save(key, copy)
        return .init(body: Data("<CopyObjectResult><ETag>&quot;\(copy.tag)&quot;</ETag></CopyObjectResult>".utf8), headers: keepsVersions ? ["x-amz-version-id": version] : [:])
      case "PUT" where query["uploadId"] != nil:
        let id = query["uploadId"]!
        guard let upload = state.uploads[id], upload.key == key, let number = Int(query["partNumber"] ?? "") else { return problem("NoSuchUpload", 404) }
        // An upload that was begun with checksums needs them for each of its parts.
        if upload.hasChecksums, checksum.isEmpty { return problem("InvalidRequest", 400, "Checksum type mismatch") }
        if faults.happens(.deniesAccess) { return problem("AccessDenied", 403) }
        let kept = faults.kept(call.body)
        let part = Part(data: kept, tag: tag(kept), sha256: checksum.isEmpty ? nil : digestSHA256(kept))
        state.uploads[id]?.parts[number] = part
        var headers = ["ETag": "\"\(part.tag)\""]
        if let sha = part.sha256 { headers["x-amz-checksum-sha256"] = sha.base64EncodedString() }
        return faults.happens(.losesAnswer) ? .lost : faults.paced(.init(headers: headers))
      case "POST":
        guard let upload = state.uploads[query["uploadId"] ?? ""], let list = XMLElement.parse(call.body)?.all("Part") else { return problem("NoSuchUpload", 404) }
        let numbers = list.compactMap { $0.text("PartNumber").flatMap(Int.init) }
        for (number, listed) in zip(numbers, list) {
          guard let part = upload.parts[number], listed.text("ETag") == "\"\(part.tag)\"" else { return problem("InvalidPart", 400) }
          if let sha = listed.text("ChecksumSHA256"), sha != part.sha256?.base64EncodedString() { return problem("InvalidPart", 400) }
          if number != numbers.last, part.data.count < 5 * 1_048_576 { return problem("EntityTooSmall", 400) }
        }
        guard !numbers.isEmpty, numbers == Array(1...numbers.count) else { return problem("InvalidPartOrder", 400) }
        if isNew, state.files[key] != nil { return problem("PreconditionFailed", 412) }
        let used = faults.used(numbers.map { upload.parts[$0]! })
        let data = faults.cut(used.reduce(into: Data()) { $0 += $1.data })
        let composite =
          used.allSatisfy { $0.sha256 != nil } ? digestSHA256(used.reduce(into: Data()) { $0 += $1.sha256 ?? Data() }).base64EncodedString() + "-\(used.count)" : nil
        let tag =
          switch style {
          case .amazon: Data(Insecure.MD5.hash(data: used.reduce(into: Data()) { $0 += Data(hexString: $1.tag) ?? Data() })).hexString + "-\(used.count)"
          case .cloudflare, .google: Data(SHA256.hash(data: data).prefix(16)).hexString + "-\(used.count)"
          }
        let version = state.save(key, Stored(data: data, tag: tag, sha256: composite, isComposite: true))
        state.uploads[query["uploadId"]!] = nil
        let result =
          "<CompleteMultipartUploadResult><Key>\(escapeXML(key))</Key><ETag>&quot;\(tag)&quot;</ETag>"
          + (composite.map { "<ChecksumSHA256>\($0)</ChecksumSHA256>" } ?? "") + "</CompleteMultipartUploadResult>"
        return .init(body: Data(result.utf8), headers: keepsVersions ? ["x-amz-version-id": version] : [:])
      case "PUT":
        if isNew, state.files[key] != nil { return problem("PreconditionFailed", 412) }
        if !call.body.isEmpty, faults.happens(.deniesAccess) { return problem("AccessDenied", 403) }
        let file = stored(faults.cut(faults.kept(call.body)), isChecked: !checksum.isEmpty)
        let version = state.save(key, file)
        return .init(headers: headers(file, version: version, checksum: true, isHead: false))
      case "DELETE" where query["versionId"] != nil:
        state.versions[key]?.removeAll { $0.id == query["versionId"] }
        state.files[key] = state.versions[key]?.first?.file
        return .init(status: 204)
      case "DELETE" where query["uploadId"] != nil:
        guard state.uploads.removeValue(forKey: query["uploadId"]!) != nil else { return problem("NoSuchUpload", 404) }
        return .init(status: 204)
      case "DELETE":
        if keepsVersions { _ = state.save(key, nil) } else { state.files[key] = nil }
        return .init(status: 204)
      default: return problem("MethodNotAllowed", 405)
      }
    }
  }
}

final class SimulatedAzure: SimulatedServices.Service {
  static let key = Data("a storage account key of 64 bytes".utf8).base64EncodedString()
  private struct Blob {
    var data: Data
    var isFolder = false
    /// Worked out for a blob saved at once, and as it was given for one put together from blocks.
    var md5: Data?
  }
  private struct State {
    var files: [String: Blob] = [:]
    var blocks: [String: Data] = [:]
  }
  private let state = Mutex(State())
  let faults = Faults()

  /// What someone else saves there meanwhile.
  func put(_ name: String, _ data: Data) { state.withLock { $0.files[name] = Blob(data: data, md5: Data(Insecure.MD5.hash(data: data))) } }
  func file(_ name: String) -> Data? { state.withLock { $0.files[name]?.data } }

  func answer(_ call: SimulatedServices.Call) -> SimulatedServices.Answer {
    func problem(_ code: String, _ status: Int) -> SimulatedServices.Answer { .init(status: status, headers: ["x-ms-error-code": code]) }
    // From "Authorize with Shared Key" in Azure's documentation.
    let own = call.headers.filter { $0.key.lowercased().hasPrefix("x-ms-") }.map { "\($0.key.lowercased()):\($0.value)" }.sorted().joined(separator: "\n")
    let resource = "/films" + call.url.path(percentEncoded: true) + call.query.sorted { $0.key < $1.key }.map { "\n\($0.key):\($0.value)" }.joined()
    let length = call.body.isEmpty ? "" : "\(call.body.count)"
    let text = "\(call.method)\n\n\n\(length)\n\(call["Content-MD5"])\n\(call["Content-Type"])\n\n\n\n\(call["If-None-Match"])\n\n\n\(own)\n\(resource)"
    let signature = Data(HMAC<SHA256>.authenticationCode(for: Data(text.utf8), using: SymmetricKey(data: Data(base64Encoded: Self.key)!)))
    if let sas = call.query["sig"] {
      // A shared access signature, for blocks that the system sends: it may only write the blob it names, until it ends.
      let blob = String(call.path.split(separator: "/", maxSplits: 1).last ?? "")
      let expires = (try? Date(call.query["se"] ?? "", strategy: .iso8601)) ?? .distantPast
      let wanted = AzureDrive.signature(
        for: "films", container: "container", blob: blob, expires: expires, isSecure: call.query["spr"] == "https", key: Data(base64Encoded: Self.key)!)
      guard call["Authorization"].isEmpty, wanted["sig"] == sas, call.query["sp"] == "w", call.query["comp"] == "block" else {
        return problem("AuthenticationFailed", 403)
      }
      guard expires > .now else { return problem("AuthenticationFailed", 403) }
    } else {
      guard call["Authorization"] == "SharedKey films:\(signature.base64EncodedString())" else { return problem("AuthenticationFailed", 403) }
    }
    if !call.body.isEmpty, call["Content-MD5"] != base64MD5(call.body) { return problem("Md5Mismatch", 400) }

    let parts = call.path.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
    guard parts[0] == "container" else { return problem("ContainerNotFound", 404) }
    let name = parts.count > 1 ? String(parts[1]) : "", query = call.query, isNew = call["If-None-Match"] == "*"
    return state.withLock { state in
      switch (call.method, query["comp"]) {
      case ("GET", "list"):
        let all = listing(Array(state.files.keys), prefix: query["prefix"] ?? "", delimiter: query["delimiter"])
        let rows = all.folders.map { "<BlobPrefix><Name>\(escapeXML($0))</Name></BlobPrefix>" }
          + all.files.map {
            let file = state.files[$0]!
            return "<Blob><Name>\(escapeXML($0))</Name><Properties><Last-Modified>Fri, 02 Jan 2026 03:04:05 GMT</Last-Modified><Content-Length>\(file.data.count)</Content-Length></Properties><Metadata>\(file.isFolder ? "<hdi_isfolder>true</hdi_isfolder>" : "")</Metadata></Blob>"
          }
        let start = Int(query["marker"] ?? "0") ?? 0, more = start + 2 < rows.count
        return .xml("<EnumerationResults><Blobs>\(rows.dropFirst(start).prefix(2).joined())</Blobs><NextMarker>\(more ? "\(start + 2)" : "")</NextMarker></EnumerationResults>")
      case ("GET", _): return state.files[name].map { .file($0.data, call["x-ms-range"]) } ?? problem("BlobNotFound", 404)
      case ("HEAD", _):
        guard let blob = state.files[name] else { return problem("BlobNotFound", 404) }
        var headers = ["Content-Length": "\(blob.data.count)", "x-ms-blob-type": "BlockBlob"]
        if let md5 = blob.md5 { headers["Content-MD5"] = md5.base64EncodedString() }
        return .init(headers: headers)
      case ("PUT", "block"):
        if faults.happens(.deniesAccess) { return problem("AuthorizationPermissionMismatch", 403) }
        let kept = faults.kept(call.body)
        state.blocks[name + query["blockid"]!] = kept
        // Of what it got, so that whoever sent it can compare.
        let answer = SimulatedServices.Answer(status: 201, headers: ["Content-MD5": base64MD5(kept)])
        return faults.happens(.losesAnswer) ? .lost : faults.paced(answer)
      case ("PUT", "blocklist"):
        if isNew, state.files[name] != nil { return problem("BlobAlreadyExists", 409) }
        let ids = XMLElement.parse(call.body)?.all("Latest").map(\.text) ?? []
        guard ids.allSatisfy({ state.blocks[name + $0] != nil }) else { return problem("InvalidBlockList", 400) }
        let data = faults.cut(faults.used(ids.map { state.blocks[name + $0]! }).reduce(into: Data()) { $0 += $1 })
        let given = call["x-ms-blob-content-md5"]
        state.files[name] = Blob(data: data, md5: given.isEmpty ? nil : Data(base64Encoded: given))
        // That's of the list of blocks, not of the blob.
        return .init(status: 201, headers: ["Content-MD5": base64MD5(call.body)])
      case ("PUT", _):
        guard call["x-ms-blob-type"] == "BlockBlob" else { return problem("MissingRequiredHeader", 400) }
        if isNew, state.files[name] != nil { return problem("BlobAlreadyExists", 409) }
        if !call.body.isEmpty, faults.happens(.deniesAccess) { return problem("AuthorizationPermissionMismatch", 403) }
        let kept = faults.cut(faults.kept(call.body)), md5 = Data(Insecure.MD5.hash(data: kept))
        state.files[name] = Blob(data: kept, isFolder: call["x-ms-meta-hdi_isfolder"] == "true", md5: md5)
        return .init(status: 201, headers: ["Content-MD5": md5.base64EncodedString()])
      case ("DELETE", _): return state.files.removeValue(forKey: name) == nil ? problem("BlobNotFound", 404) : .init(status: 202)
      default: return problem("UnsupportedHttpVerb", 405)
      }
    }
  }
}
