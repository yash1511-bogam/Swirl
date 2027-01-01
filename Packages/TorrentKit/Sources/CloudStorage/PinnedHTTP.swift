import CCurl
#if os(Android) || os(Linux)
import Crypto
#else
import CryptoKit
#endif
import Foundation
import NetworkRoute
import Synchronization

/// Requests over HTTPS to a server whose own certificate the person trusted, such as a NAS's, sent with libcurl, which takes
/// only that certificate's key (`CURLOPT_PINNEDPUBLICKEY`). Only Android uses it, and Linux for Swirl Server: Foundation there
/// takes the system's decision about every certificate and can't be told about another, while `ServerTrust` decides on Apple's
/// systems. Like the rest of `.cloud`, they go the route's way, straight there or through the relay (`FTPWay`), and stop when
/// that changes.
///
/// The person trusts a certificate by its SHA-256 fingerprint, and libcurl compares public keys. So the server's certificate is
/// fetched first, without sending anything, and only when it's the trusted one is its key pinned. A certificate that the
/// system trusts goes the usual way, also once the NAS has one of an authority.
enum PinnedHTTP {
  /// What a server's certificate means for its requests.
  enum Decision: Sendable, Equatable {
    /// The system trusts it, so requests go the usual way.
    case system
    /// It's the one the person trusted, and only its key is taken: "sha256//…".
    case pinned(key: String)
    /// It's neither, so nothing is sent. Its fingerprint is what the person is shown.
    case refused(fingerprint: String)
  }

  /// `ServerTrust.evaluate`'s answer, except that the trusted certificate is looked at first, which needs no other
  /// connection. Nil when the system's trust is needed and not known yet.
  static func decision(certificate: Data, pinned: String, systemTrusts: Bool?) -> Decision? {
    if ServerTrust.normalized(ServerTrust.fingerprint(of: certificate)) == ServerTrust.normalized(pinned), let key = Self.key(of: certificate) {
      return .pinned(key: key)
    }
    guard let systemTrusts else { return nil }
    return systemTrusts ? .system : .refused(fingerprint: ServerTrust.fingerprint(of: certificate))
  }

  /// What CURLOPT_PINNEDPUBLICKEY takes for a certificate's key: "sha256//" and the Base64 of the SHA-256 of its
  /// SubjectPublicKeyInfo.
  static func key(of certificate: Data) -> String? {
    publicKeyInfo(of: certificate).map { "sha256//" + Data(SHA256.hash(data: $0)).base64EncodedString() }
  }

  /// The certificate in the PEM that curl gives, as DER. Nil for anything else.
  static func certificate(fromPEM text: String) -> Data? {
    let begin = "-----BEGIN CERTIFICATE-----", end = "-----END CERTIFICATE-----"
    guard text.utf8.count <= Self.mostCertificate * 2, let start = text.range(of: begin), let stop = text.range(of: end, range: start.upperBound..<text.endIndex)
    else { return nil }
    let body = text[start.upperBound..<stop.lowerBound].filter { !$0.isWhitespace }
    guard let der = Data(base64Encoded: String(body)), der.count <= Self.mostCertificate, der.first == 0x30 else { return nil }
    return der
  }

  /// More than any certificate has.
  static let mostCertificate = 64 * 1024

  /// The SubjectPublicKeyInfo of an X.509 certificate in DER (RFC 5280, 4.1), with its tag and length, as curl hashes it.
  static func publicKeyInfo(of certificate: Data) -> Data? {
    guard certificate.count <= mostCertificate else { return nil }
    let bytes = [UInt8](certificate)
    guard let outer = element(bytes, at: 0), outer.tag == 0x30, outer.end == bytes.count, let signed = element(bytes, at: outer.content),
      signed.tag == 0x30
    else { return nil }
    var at = signed.content
    // The version is only there from version 2 on.
    if let version = element(bytes, at: at), version.tag == 0xA0, version.end <= signed.end { at = version.end }
    // Before the key: the serial number, the signature's algorithm, the issuer, the validity and the subject.
    for tag: UInt8 in [0x02, 0x30, 0x30, 0x30, 0x30] {
      guard let field = element(bytes, at: at), field.tag == tag, field.end <= signed.end else { return nil }
      at = field.end
    }
    guard let key = element(bytes, at: at), key.tag == 0x30, key.end <= signed.end else { return nil }
    return Data(bytes[at..<key.end])
  }

  /// One DER element: its tag, where its content starts and where it ends. Only lengths that DER allows, of up to four
  /// bytes, and inside what's there.
  private static func element(_ bytes: [UInt8], at index: Int) -> (tag: UInt8, content: Int, end: Int)? {
    guard index >= 0, index < bytes.count - 1 else { return nil }
    let tag = bytes[index]
    // Tags that take more bytes aren't among a certificate's first fields.
    guard tag & 0x1F != 0x1F else { return nil }
    var length = Int(bytes[index + 1]), content = index + 2
    if length & 0x80 != 0 {
      // 0x80 alone would be an indefinite length, which DER doesn't have.
      let count = length & 0x7F
      guard count >= 1, count <= 4, count <= bytes.count - content else { return nil }
      length = bytes[content..<content + count].reduce(0) { $0 << 8 | Int($1) }
      content += count
    }
    guard length <= bytes.count - content else { return nil }
    return (tag, content, content + length)
  }

  // MARK: Requests

  /// What was decided for each server and certificate the person trusted, so that it's asked once. A refusal isn't kept: the
  /// next request looks again.
  private static let decided = Mutex<[String: Decision]>([:])
  /// Connections that are free, by server, key and way, so that the next request goes on one of them.
  private static let idle = Mutex<[String: [Handle]]>([:])
  private static let queue = DispatchQueue(label: "Swirl.pinned-https", qos: .utility, attributes: .concurrent)

  /// A libcurl handle, which keeps its connection between requests. It does one request at a time.
  private final class Handle: @unchecked Sendable {
    let pointer: UnsafeMutableRawPointer
    init?() {
      guard let pointer = ccurl_open() else { return nil }
      self.pointer = pointer
    }
    deinit { ccurl_close(pointer) }
  }

  /// The key a request to `url` is sent with, or nil for the usual way. Throws `CloudError.untrustedCertificate` when the
  /// server's certificate is neither the trusted one nor one the system trusts, after `trust` noted its fingerprint.
  static func key(for url: URL?, trust: ServerTrust?, router: NetworkRouter, relay: LocalRelay) async throws -> String? {
    guard let trust, let pinned = trust.pinned, let url, let server = Self.server(of: url) else { return nil }
    let entry = pinned + "|" + server
    if let known = decided.withLock({ $0[entry] }) { return try use(known, trust: trust) }
    let host = url.host() ?? ""
    let way = try await FTPWay.current(.cloud, to: host, router: router, relay: relay)
    let probed = try await probe(url, way: way, checksSystem: false, router: router)
    guard probed.code == 0 else { throw problem(probed.code, host: host, way: way, router: router) }
    // A certificate that can't be read can't be the trusted one.
    guard let certificate = probed.certificate else { throw CloudError.untrustedCertificate }
    var found = Self.decision(certificate: certificate, pinned: pinned, systemTrusts: nil)
    if found == nil {
      let verified = try await probe(url, way: way, checksSystem: true, router: router)
      if verified.code != 0, !isCertificateProblem(verified.code) { throw problem(verified.code, host: host, way: way, router: router) }
      found = Self.decision(certificate: certificate, pinned: pinned, systemTrusts: verified.code == 0)
    }
    guard let decision = found else { throw CloudError.untrustedCertificate }
    switch decision {
    case .refused: break
    case .system, .pinned:
      decided.withLock { decided in
        // A few servers are all anyone has. More would only be from addresses that changed.
        if decided.count >= 64 { decided = [:] }
        decided[entry] = decision
      }
    }
    return try use(decision, trust: trust)
  }

  /// After the usual way refused a server's certificate: which one it was, so that the person can say yes to it or is told
  /// that it changed. Nothing is noted when the system trusts it after all, and the failure had another reason. What was
  /// decided for the server is forgotten, so the next request decides again.
  static func noteRefusal(at url: URL?, trust: ServerTrust?, router: NetworkRouter, relay: LocalRelay) async {
    guard let trust, let url, let server = Self.server(of: url), let host = url.host() else { return }
    if let pinned = trust.pinned { _ = decided.withLock { $0.removeValue(forKey: pinned + "|" + server) } }
    guard let way = try? await FTPWay.current(.cloud, to: host, router: router, relay: relay),
      let probed = try? await probe(url, way: way, checksSystem: false, router: router), probed.code == 0, let certificate = probed.certificate,
      let verified = try? await probe(url, way: way, checksSystem: true, router: router), isCertificateProblem(verified.code)
    else { return }
    let fingerprint = ServerTrust.fingerprint(of: certificate)
    // The one the person trusted already isn't put to them again: the next request decides anew, and takes it.
    guard ServerTrust.normalized(fingerprint) != trust.pinned else { return }
    trust.refuse(fingerprint)
  }

  private static func use(_ decision: Decision, trust: ServerTrust) throws -> String? {
    switch decision {
    case .system: return nil
    case .pinned(let key): return key
    case .refused(let fingerprint):
      trust.refuse(fingerprint)
      throw CloudError.untrustedCertificate
    }
  }

  /// "host:port" of an HTTPS address, or nil for any other.
  private static func server(of url: URL) -> String? {
    guard url.scheme?.lowercased() == "https", let host = url.host()?.lowercased(), !host.isEmpty else { return nil }
    return "\(host):\(url.port ?? 443)"
  }

  /// curl's codes for a certificate that wasn't taken, or a TLS that didn't start.
  private static func isCertificateProblem(_ code: Int32) -> Bool { [35, 51, 53, 54, 58, 59, 60, 64, 66, 77, 80, 82, 83, 90, 91, 98].contains(code) }

  /// What curl's code means, in the cloud's words. Through the relay, curl only sees the connection fail: when the route
  /// was why, it says so.
  private static func problem(_ code: Int32, host: String, way: FTPWay, router: NetworkRouter) -> any Error {
    if way.proxy != nil, [5, 6, 7, 28, 52, 55, 56, 97].contains(code), let refusal = router.refusal(.cloud, to: host) { return refusal }
    if isCertificateProblem(code) { return CloudError.untrustedCertificate }
    return switch code {
    case 6: CloudError.hostNotFound(host)
    case 7: CloudError.refused(host)
    case 28: CloudError.timedOut
    case 42: CancellationError()
    case 5, 18, 52, 55, 56, 97: CloudError.offline
    default: CloudError.busy
    }
  }

  /// Connects to the server without sending anything. Without the system's check it fetches the certificate; with it, the
  /// code says whether the system trusts it.
  private static func probe(_ url: URL, way: FTPWay, checksSystem: Bool, router: NetworkRouter) async throws -> (code: Int32, certificate: Data?) {
    let cancelled = Flag()
    let watch = router.watch(way.route) { cancelled.set() }
    defer { watch.cancel() }
    let result: (code: Int32, pem: String?) = await withTaskCancellationHandler {
      await withCheckedContinuation { continuation in
        queue.async {
          // Its own handle, which isn't used for anything else: a connection that only connected isn't used again.
          guard let handle = Handle() else { return continuation.resume(returning: (2, nil)) }
          let check = checksSystem ? ccurl_check_system : ccurl_check_none
          let code = withStrings([url.absoluteString, "GET"] + (way.proxy.map { [$0] } ?? [])) { texts in
            var request = ccurl_http_request(
              url: texts[0], method: texts[1], headers: nil, header_count: 0, body_size: CCURL_NO_BODY, check: check, pinned_key: nil, probe: 1,
              patience: 20, proxy: texts.count > 2 ? texts[2] : nil)
            var status = 0
            return ccurl_http(
              handle.pointer, &request, { _, count, _ in count }, { _, count, _ in count }, { _, _, _ in 0 },
              { context, _ in Unmanaged<Flag>.fromOpaque(context!).takeUnretainedValue().isSet ? 1 : 0 }, Unmanaged.passUnretained(cancelled).toOpaque(),
              &status)
          }
          var pem: String?
          if code == 0, !checksSystem {
            let length = ccurl_certificate(handle.pointer, nil, 0)
            if length > 0, length <= mostCertificate * 2 {
              var text = [CChar](repeating: 0, count: length + 1)
              if ccurl_certificate(handle.pointer, &text, text.count) == length {
                pem = String(decoding: text.prefix(length).map { UInt8(bitPattern: $0) }, as: UTF8.self)
              }
            }
          }
          continuation.resume(returning: (code, pem))
        }
      }
    } onCancel: {
      cancelled.set()
    }
    try Task.checkCancellation()
    return (result.code, result.pem.flatMap(certificate(fromPEM:)))
  }

  /// One request, with the key, on a connection that's free or a new one. The answer is limited like `HTTPClient`'s.
  static func load(
    _ request: URLRequest, body: Data?, limit: Int, progress: (@Sendable (Int64) -> Void)?, key: String, trust: ServerTrust, router: NetworkRouter,
    relay: LocalRelay
  ) async throws -> (Data, URLResponse) {
    guard let url = request.url, let server = Self.server(of: url), let host = url.host() else { throw CloudError.busy }
    let method = request.httpMethod ?? "GET"
    var lines: [String] = []
    var announced: Int64?
    for (name, value) in request.allHTTPHeaderFields ?? [:] {
      // A line break would start another header, or the body.
      guard !(name + value).unicodeScalars.contains(where: { $0.value < 32 && $0 != "\t" || $0.value == 127 }) else { throw CloudError.invalidName }
      switch name.lowercased() {
      case "content-length": announced = Int64(value.trimmingCharacters(in: .whitespaces))
      // curl writes these itself.
      case "transfer-encoding", "expect", "host", "connection": break
      default: lines.append("\(name): \(value)")
      }
    }
    let content = body ?? request.httpBody
    let stream = content == nil ? request.httpBodyStream : nil
    let size: Int64 = if let content { Int64(content.count) } else if stream != nil { announced ?? -1 } else { CCURL_NO_BODY }
    let way = try await FTPWay.current(.cloud, to: host, router: router, relay: relay)
    let exchange = Exchange(limit: limit, body: content, stream: stream, progress: progress)
    // Straight there, nothing else would end a connection that the route left behind.
    let watch = router.watch(way.route) { exchange.stop(stale: true) }
    defer { watch.cancel() }
    let pool = server + "|" + key + "|" + (way.proxy ?? "")
    let patience = Int(min(max(request.timeoutInterval, 10), 600))
    // Curl's queue gets a copy that can't change anymore.
    let headerLines = lines
    let (code, status) = await withTaskCancellationHandler {
      await withCheckedContinuation { (continuation: CheckedContinuation<(Int32, Int), Never>) in
        queue.async {
          guard let handle = idle.withLock({ $0[pool]?.popLast() }) ?? Handle() else { return continuation.resume(returning: (2, 0)) }
          exchange.stream?.open()
          let context = Unmanaged.passUnretained(exchange).toOpaque()
          var status = 0
          let code = withStrings([url.absoluteString, method, key] + headerLines + (way.proxy.map { [$0] } ?? [])) { texts in
            let headers = Array(texts[3..<3 + headerLines.count])
            return headers.withUnsafeBufferPointer { headers in
              var request = ccurl_http_request(
                url: texts[0], method: texts[1], headers: headers.baseAddress, header_count: Int32(headers.count), body_size: size, check: ccurl_check_pinned,
                pinned_key: texts[2], probe: 0, patience: patience, proxy: texts.count > 3 + headerLines.count ? texts[3 + headerLines.count] : nil)
              return ccurl_http(
                handle.pointer, &request,
                { bytes, count, context in Unmanaged<Exchange>.fromOpaque(context!).takeUnretainedValue().takeHead(bytes, count) },
                { bytes, count, context in Unmanaged<Exchange>.fromOpaque(context!).takeUnretainedValue().takeBody(bytes, count) },
                { bytes, count, context in Unmanaged<Exchange>.fromOpaque(context!).takeUnretainedValue().give(bytes, count) },
                { context, sent in
                  let exchange = Unmanaged<Exchange>.fromOpaque(context!).takeUnretainedValue()
                  exchange.progress?(sent)
                  return exchange.isStopped ? 1 : 0
                }, context, &status)
            }
          }
          exchange.stream?.close()
          // A connection that failed may be in any state, so the next request starts a new one.
          if code == 0 {
            idle.withLock { idle in
              if idle[pool, default: []].count < 4 { idle[pool, default: []].append(handle) }
            }
          }
          continuation.resume(returning: (code, status))
        }
      }
    } onCancel: {
      exchange.stop(stale: false)
    }
    try Task.checkCancellation()
    guard code == 0 else {
      if exchange.isTooLarge { throw CloudError.server(String(localized: "The server sent much more than expected.")) }
      // The route changed under it, which isn't the person stopping it: it goes again, the new way.
      if exchange.isStale { throw CloudError.offline }
      // Its key isn't the one anymore: the person is told which certificate it has now.
      if code == 90 {
        _ = decided.withLock { $0.removeValue(forKey: (trust.pinned ?? "") + "|" + server) }
        _ = try await self.key(for: url, trust: trust, router: router, relay: relay)
        throw CloudError.untrustedCertificate
      }
      throw problem(code, host: host, way: way, router: router)
    }
    guard let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: exchange.version, headerFields: exchange.fields) else { throw CloudError.busy }
    return (exchange.received, response)
  }

  /// What a request sends and gets. Only its curl thread touches it, except for stopping, which is safe from anywhere.
  private final class Exchange: @unchecked Sendable {
    let limit: Int
    let body: Data?
    let stream: InputStream?
    let progress: (@Sendable (Int64) -> Void)?
    private(set) var received = Data()
    private(set) var fields: [String: String] = [:]
    private(set) var version = "HTTP/1.1"
    private(set) var isTooLarge = false
    private var names: [String: String] = [:]
    private var headBytes = 0
    private var offset = 0
    private let stopped = Mutex<(isStopped: Bool, isStale: Bool)>((false, false))

    init(limit: Int, body: Data?, stream: InputStream?, progress: (@Sendable (Int64) -> Void)?) {
      self.limit = limit
      self.body = body
      self.stream = stream
      self.progress = progress
    }

    var isStopped: Bool { stopped.withLock { $0.isStopped } }
    var isStale: Bool { stopped.withLock { $0.isStale } }

    /// Ends the request: the person stopped it, or the route changed. A body that waits to be read is ended too.
    func stop(stale: Bool) {
      stopped.withLock { state in
        if !state.isStopped { state.isStale = stale }
        state.isStopped = true
      }
      stream?.close()
    }

    /// A line of the answer's head. One that starts with "HTTP/" starts another answer, such as after "100 Continue".
    func takeHead(_ bytes: UnsafeMutablePointer<CChar>, _ count: Int) -> Int {
      headBytes += count
      // A head without end would fill the memory.
      guard headBytes <= 256 * 1024, names.count < 500 else {
        isTooLarge = true
        return 0
      }
      let line = String(decoding: UnsafeRawBufferPointer(start: bytes, count: count), as: UTF8.self).trimmingCharacters(in: .newlines)
      if line.hasPrefix("HTTP/") {
        version = String(line.prefix { $0 != " " })
        fields = [:]
        names = [:]
      } else if let colon = line.firstIndex(of: ":") {
        let name = line[..<colon].trimmingCharacters(in: .whitespaces), value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else { return count }
        // The same name twice is one field with both values, whatever its letters.
        if let known = names[name.lowercased()], let before = fields[known] {
          fields[known] = before + ", " + value
        } else {
          names[name.lowercased()] = name
          fields[name] = value
        }
      }
      return count
    }

    func takeBody(_ bytes: UnsafeMutablePointer<CChar>, _ count: Int) -> Int {
      // A larger answer is stopped, and never kept in memory.
      guard received.count + count <= limit else {
        isTooLarge = true
        received = Data()
        return 0
      }
      received.append(UnsafeRawPointer(bytes).assumingMemoryBound(to: UInt8.self), count: count)
      return count
    }

    /// Fills curl's buffer with what's sent next. 0 is the end.
    func give(_ bytes: UnsafeMutablePointer<CChar>, _ count: Int) -> Int {
      if isStopped { return ccurl_stop }
      if let body {
        let length = min(count, body.count - offset)
        guard length > 0 else { return 0 }
        let from = body.startIndex + offset
        body.copyBytes(to: UnsafeMutableRawPointer(bytes).assumingMemoryBound(to: UInt8.self), from: from..<from + length)
        offset += length
        return length
      }
      guard let stream else { return 0 }
      let read = stream.read(UnsafeMutableRawPointer(bytes).assumingMemoryBound(to: UInt8.self), maxLength: count)
      return read < 0 ? ccurl_stop : read
    }
  }

  /// Copies of texts for C, which are wiped afterwards: one of them may hold a password or a key.
  private static func withStrings<R>(_ strings: [String], _ body: ([UnsafePointer<CChar>]) -> R) -> R {
    let copies = strings.map { strdup($0)! }
    defer {
      for copy in copies {
        ccurl_wipe(copy)
        free(copy)
      }
    }
    return body(copies.map { UnsafePointer($0) })
  }
}
