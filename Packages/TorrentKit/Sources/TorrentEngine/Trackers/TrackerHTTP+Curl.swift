#if os(Android) || os(Linux)
import CCurl
import Foundation
import Network
import Synchronization

/// Android and Linux: the stand-ins for Network.framework have no TLS, so curl carries the request (CCurl/tracker.c), to the one address
/// that was looked up the route's way instead of one of its own lookup, over that kind of address only, and bound to the
/// route's network at the socket. The head is read as strictly as on Apple's systems, and the body unpacked the same way.
extension TrackerHTTP {
  static func exchange(
    _ target: Target, at address: PeerAddress, decision: NetworkDecision, request: NetworkRequest, fields: [(String, String)], limit: Int,
    deadline: ContinuousClock.Instant, factory: NetworkFactory
  ) async throws -> Fetched {
    var interface: NWInterface?
    if case .bound(let wanted) = decision {
      guard let system = factory.systemInterface(for: wanted) else {
        throw Unreachable(failure: .network(NetworkRefusal.missingInterface(wanted.name).localizedDescription))
      }
      interface = system
    }
    let left = deadline - .now
    guard left > .zero else { throw TrackerError.timedOut }
    let exchange = CurlExchange(limit: limit, interface: interface)
    // Among the factory's connections, so that it ends like them as soon as the route goes another way.
    let link = CurlLink(exchange)
    factory.adopt(link, request: request, route: decision.route)
    defer { withExtendedLifetime(link) {} }
    let lines = fields.map { "\($0.0): \($0.1)\n" }.joined()
    let (code, status) = await withTaskCancellationHandler {
      await withCheckedContinuation { (continuation: CheckedContinuation<(Int32, Int), Never>) in
        // curl blocks while it works, which the threads that tasks share mustn't.
        DispatchQueue.global(qos: .utility).async {
          continuation.resume(returning: perform(target, address, lines: lines, timeout: left, exchange: exchange))
        }
      }
    } onCancel: {
      exchange.stop()
    }
    if exchange.isStopped {
      if Task.isCancelled { throw CancellationError() }
      throw TrackerError.network(ChannelError.closed.description)
    }
    // 63: longer than the limit, as the server said beforehand.
    if exchange.isTooLarge || code == 63 { throw HTTPResponseProblem.tooLarge.trackerError }
    // Nothing but an interim answer, such as another protocol that nobody asked for.
    if code != 0, code != 28, let head = exchange.parsedHead(), head.status < 200 { throw TrackerError.invalidResponse }
    guard code == 0 else { throw failure(code, deadline: deadline) }
    // The last answer is a final one, and its framing passes the checks it would pass on Apple's systems.
    guard let head = exchange.parsedHead(), head.status == status, head.status >= 200 else { throw TrackerError.invalidResponse }
    if let problem = HTTPResponseReader.framingProblem(of: head, bodyLimit: limit) { throw problem.trackerError }
    return Fetched(head: head, body: exchange.body)
  }

  private static func perform(_ target: Target, _ address: PeerAddress, lines: String, timeout: Duration, exchange: CurlExchange) -> (Int32, Int) {
    let milliseconds = Int(timeout.components.seconds) * 1000 + Int(timeout.components.attoseconds / 1_000_000_000_000_000)
    let opening = min(milliseconds, Int(connectLimit.components.seconds) * 1000)
    // The name stays in the address, for the Host field and the certificate, and curl goes to this address with it.
    let resolve =
      PeerAddress.numericHost(target.host) == nil ? "\(target.host):\(target.port):\(address.isIPv6 ? "[\(address.host)]" : address.host)" : nil
    var status = 0
    let context = Unmanaged.passUnretained(exchange).toOpaque()
    let code = target.url.absoluteString.withCString { url in
      lines.withCString { headers in
        withOptionalCString(resolve) { resolve in
          var request = ccurl_tracker_request(
            url: url, resolve: resolve, family: address.isIPv6 ? 6 : 4, headers: headers, timeout_ms: max(milliseconds, 1),
            connect_timeout_ms: max(opening, 1), limit: exchange.limit)
          return ccurl_tracker_get(
            &request,
            { bytes, count, context in Unmanaged<CurlExchange>.fromOpaque(context!).takeUnretainedValue().takeHead(bytes, count) },
            { bytes, count, context in Unmanaged<CurlExchange>.fromOpaque(context!).takeUnretainedValue().takeBody(bytes, count) },
            { context, fd in Unmanaged<CurlExchange>.fromOpaque(context!).takeUnretainedValue().bind(fd) },
            { context in Unmanaged<CurlExchange>.fromOpaque(context!).takeUnretainedValue().isStopped ? 1 : 0 }, context, &status)
        }
      }
    }
    return (code, status)
  }

  private static func withOptionalCString<R>(_ text: String?, _ body: (UnsafePointer<CChar>?) -> R) -> R {
    guard let text else { return body(nil) }
    return text.withCString { body($0) }
  }

  /// What curl's error code means here.
  private static func failure(_ code: Int32, deadline: ContinuousClock.Instant) -> any Error {
    let words = String(cString: ccurl_tracker_problem(code))
    switch code {
    case 28: return TrackerError.timedOut
    // No connection to this address, or its socket couldn't be bound: the next address may work.
    case 5, 6, 7, 45: return Unreachable(failure: .network(ChannelError.refused(words).description))
    // The certificate, or anything else of TLS.
    case 35, 51, 53, 54, 58, 59, 60, 64, 66, 77, 80, 82, 83, 90, 91, 98:
      return TrackerError.network(String(localized: "Swirl couldn’t make a secure connection to the tracker."))
    // What came wasn't HTTP, ended before the length it said, or was packed in a way it wasn't asked for.
    case 8, 18, 61: return TrackerError.invalidResponse
    default: return ContinuousClock.now >= deadline ? TrackerError.timedOut : TrackerError.network(ChannelError.refused(words).description)
    }
  }

  /// Stands for curl's connection among the factory's, which closes it when the way it went isn't the route's anymore.
  private final class CurlLink: PeerChannel {
    let exchange: CurlExchange

    init(_ exchange: CurlExchange) { self.exchange = exchange }

    var kind: PeerChannelKind { .tcp }
    var remoteAddress: PeerAddress? { nil }
    var localAddress: PeerAddress? { nil }
    func open(timeout: Duration) async throws {}
    func receive(exactly count: Int) async throws -> Data { throw ChannelError.closed }
    func receive(upTo maximum: Int) async throws -> Data { throw ChannelError.closed }
    func enqueue(_ data: Data, completion: @escaping @Sendable ((any Error)?) -> Void) { completion(ChannelError.closed) }
    func close() { exchange.stop() }
  }

  /// What curl hands over while it works, on its own thread. It's read once curl is done; only `stop` comes from elsewhere.
  private final class CurlExchange: @unchecked Sendable {
    let limit: Int
    let interface: NWInterface?
    private let stopped = Mutex(false)
    private var head: [UInt8] = []
    private var isHeadDone = false
    private var answers = 0
    private(set) var body = Data()
    private(set) var isTooLarge = false

    init(limit: Int, interface: NWInterface?) {
      self.limit = limit
      self.interface = interface
    }

    var isStopped: Bool { stopped.withLock { $0 } }
    func stop() { stopped.withLock { $0 = true } }

    /// One line of a head. Every answer starts with its status line, interim ones too, and only the last one counts. What
    /// comes after its empty line are trailers, which aren't used.
    func takeHead(_ bytes: UnsafeMutablePointer<CChar>, _ count: Int) -> Int {
      let line = UnsafeRawBufferPointer(start: bytes, count: count)
      if line.starts(with: "HTTP/".utf8) {
        answers += 1
        guard answers <= HTTPResponseReader.interimLimit + 1 else { return 0 }
        head = []
        isHeadDone = false
      }
      guard !isHeadDone else { return count }
      guard head.count + count <= HTTPResponseReader.headLimit + 4 else {
        isTooLarge = true
        return 0
      }
      head.append(contentsOf: line)
      if count == 2, line[0] == 13, line[1] == 10 { isHeadDone = true }
      return count
    }

    func takeBody(_ bytes: UnsafeMutablePointer<CChar>, _ count: Int) -> Int {
      guard body.count + count <= limit else {
        isTooLarge = true
        return 0
      }
      body.append(UnsafeRawPointer(bytes).assumingMemoryBound(to: UInt8.self), count: count)
      return count
    }

    /// Binds a new socket to the route's network before it connects. Without one, it goes the way the system chooses.
    func bind(_ fd: Int32) -> Int32 {
      guard let interface else { return 0 }
      #if os(Android)
      return AndroidNetwork.bind(fd, to: interface) == 0 ? 0 : 1
      #else
      return LinuxNetwork.bind(fd, to: interface) == 0 ? 0 : 1
      #endif
    }

    /// The last answer's head, without the empty line that ends it.
    func parsedHead() -> HTTPResponseHead? {
      guard isHeadDone, head.count >= 4 else { return nil }
      return try? HTTPResponseHead.parse(head[0..<(head.count - 4)])
    }
  }
}
#endif
