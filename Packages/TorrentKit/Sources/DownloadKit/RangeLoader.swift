import Foundation
import Synchronization

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Loads parts of files from web servers, for web seeds: torrents whose files are also on an ordinary web server (BEP 19),
/// or behind a script that hands out pieces (BEP 17).
///
/// Every address comes from a stranger. Only http and https are used, never this device or the same network, and that's
/// checked again after every redirect and every name lookup. Nothing is ever signed in, no cookies are sent or kept, only a
/// few headers go out, and no answer may be larger than what was asked for. With a validator from an earlier answer, the
/// file has to be the same one still (RFC 9110 `If-Range`).
public final class WebRangeLoader: Sendable {
  public struct Limits: Sendable {
    /// Connections kept open to one server, for the next requests.
    public var connectionsPerServer = 4
    /// The longest a request may wait for its answer, or for more of it.
    public var stall: Duration = .seconds(30)
    /// The longest one request may take as a whole.
    public var deadline: Duration = .seconds(300)
    /// A whole file of at most this size is taken from a server that ignores ranges, and the part is cut out of it.
    public var smallFile: Int64 = 1 << 20
    /// The most bytes `load` keeps in memory for one request.
    public var largestPart: Int64 = 64 << 20
    public var redirects = 5

    public init() {}
  }

  /// The bytes that came, and what the server said about its file.
  public struct Part: Sendable {
    public var data: Data
    public var validator: DownloadValidator?
    /// The whole file's size, where the server said.
    public var size: Int64?
  }

  /// What the server said about its file, after its bytes were handed over.
  public struct Answer: Sendable {
    public var validator: DownloadValidator?
    public var size: Int64?
  }

  /// Why loading failed, how long the server asked to wait before the next try, and how many bytes came before.
  public struct Failure: Error, Sendable {
    public var error: DownloadError
    public var retryAfter: TimeInterval?
    public var received: Int64

    public init(_ error: DownloadError, retryAfter: TimeInterval? = nil, received: Int64 = 0) {
      self.error = error
      self.retryAfter = retryAfter
      self.received = received
    }
  }

  private let client: WebClient
  private let limits: Limits
  private let bandwidth: (any DownloadBandwidth)?
  private let idle = Mutex<[String: [Connection]]>([:])

  /// - Parameter bandwidth: The limits that every delivered byte counts against, such as the engine's.
  public init(network: any DownloadNetwork = RoutedDownloadNetwork(), limits: Limits = Limits(), bandwidth: (any DownloadBandwidth)? = nil, userAgent: String = "Swirl/1.0") {
    client = WebClient(network: network, userAgent: userAgent, timeout: max(limits.stall.inSeconds, 5))
    self.limits = limits
    self.bandwidth = bandwidth
  }

  deinit { close() }

  /// Bytes `range` of the file at `url`, kept in memory, which whoever asks has to have room for.
  public func load(_ range: Range<Int64>, of url: URL, size: Int64? = nil, validator: DownloadValidator? = nil) async throws -> Part {
    guard range.upperBound - range.lowerBound <= limits.largestPart else { throw Failure(.tooMuch) }
    var data = Data()
    data.reserveCapacity(Int(range.upperBound - range.lowerBound))
    let answer = try await stream(range, of: url, size: size, validator: validator) { data.append($0) }
    return Part(data: data, validator: answer.validator, size: answer.size)
  }

  /// Bytes `range` of the file at `url`, handed over in order as they arrive. If it throws, what was handed over must be
  /// thrown away: an address that turns out to be in the same network is only known at the end.
  /// - Parameter allowsLocal: The person gave this address themselves, so it may be on this device or in the same network.
  ///   A redirect only leads on to another such address from one that is.
  public func stream(
    _ range: Range<Int64>, of url: URL, size: Int64? = nil, validator: DownloadValidator? = nil, allowsLocal: Bool = false,
    into deliver: (Data) async throws -> Void
  ) async throws -> Answer {
    guard range.lowerBound >= 0, !range.isEmpty, range.upperBound <= (size ?? DownloadLimits.largestFile) else { throw Failure(.wrongAnswer) }
    var request = WebClient.Request(url: url)
    request.allowsLocal = allowsLocal
    request.redirectLimit = limits.redirects
    request.headers["Range"] = "bytes=\(range.lowerBound)-\(range.upperBound - 1)"
    if let ifRange = validator?.ifRange { request.headers["If-Range"] = ifRange }
    let wanted = range.upperBound - range.lowerBound
    return try await run(request) { facts in
      if let encoding = facts.encoding, !encoding.isEmpty { throw Failure(.wrongAnswer) }
      switch facts.status {
      case 206:
        guard let content = facts.range, content.range == range else { throw Failure(.wrongAnswer) }
        if let size, let theirs = content.size, theirs != size { throw Failure(.changed) }
        if let validator, let theirs = facts.validator, !validator.isSame(as: theirs) { throw Failure(.changed) }
        return (skip: 0, take: wanted, isWhole: false)
      case 200:
        // With `If-Range`, a whole answer means the file changed, unless the server just can't send parts.
        if let validator, !validator.isSame(as: facts.validator) { throw Failure(.changed) }
        let total = facts.length ?? size
        if let size, let total, total != size { throw Failure(.changed) }
        if range.lowerBound == 0, let total, total == range.upperBound { return (skip: 0, take: wanted, isWhole: true) }
        if let total, total <= limits.smallFile, total >= range.upperBound { return (skip: range.lowerBound, take: wanted, isWhole: true) }
        throw Failure(.ignoresRanges)
      default:
        throw Self.problem(facts, host: AddressRules.host(of: url) ?? "")
      }
    } deliver: { chunk in
      try await deliver(chunk)
    }
  }

  /// An answer that's exactly `length` bytes, from an address that says itself which bytes it wants (BEP 17).
  /// A busy script says in the body of its 503 how many seconds to wait (BEP 17), which counts like `Retry-After`.
  public func loadWhole(_ url: URL, length: Int, allowsLocal: Bool = false) async throws -> Part {
    guard length > 0, Int64(length) <= limits.largestPart else { throw Failure(.tooMuch) }
    var data = Data()
    data.reserveCapacity(length)
    var request = WebClient.Request(url: url)
    request.allowsLocal = allowsLocal
    let answer = try await run(request, waitInBody: true) { facts in
      if let encoding = facts.encoding, !encoding.isEmpty { throw Failure(.wrongAnswer) }
      guard facts.status == 200 else { throw Self.problem(facts, host: AddressRules.host(of: url) ?? "") }
      if let announced = facts.length, announced != Int64(length) { throw Failure(announced > Int64(length) ? .tooMuch : .wrongAnswer) }
      return (skip: 0, take: Int64(length), isWhole: false)
    } deliver: { chunk in
      data.append(chunk)
    }
    return Part(data: data, validator: answer.validator, size: nil)
  }

  /// Closes the connections that are kept open.
  public func close() {
    let all = idle.withLock { pool -> [Connection] in
      defer { pool = [:] }
      return pool.values.flatMap { $0 }
    }
    for connection in all { connection.close() }
  }

  /// Sends `request`, lets `plan` decide from the answer which of its bytes are wanted, and hands those over.
  private func run(
    _ base: WebClient.Request, waitInBody: Bool = false, plan: (ResponseFacts) throws -> (skip: Int64, take: Int64, isWhole: Bool),
    deliver: (Data) async throws -> Void
  ) async throws -> Answer {
    var request = base
    request.redirectLimit = limits.redirects
    let host = AddressRules.host(of: request.url) ?? ""
    let connection = take(host)
    var received: Int64 = 0
    var retryAfter: TimeInterval?
    do {
      let answer = try await client.send(request, on: connection)
      let limits = limits
      let watch = Task { await Self.watch(answer.exchange, stall: limits.stall, deadline: limits.deadline) }
      defer { watch.cancel() }
      retryAfter = answer.facts.retryAfter
      let wanted: (skip: Int64, take: Int64, isWhole: Bool)
      do {
        wanted = try plan(answer.facts)
      } catch {
        if waitInBody, answer.facts.status == 503, let wait = await Self.waitInBody(answer.exchange) {
          throw Failure(.busy, retryAfter: answer.facts.retryAfter ?? wait)
        }
        await answer.exchange.drain()
        throw error
      }
      var skipped: Int64 = 0
      while received < wanted.take, let chunk = try await answer.exchange.next() {
        var piece = chunk
        if skipped < wanted.skip {
          let drop = min(Int64(piece.count), wanted.skip - skipped)
          skipped += drop
          piece = Data(piece.dropFirst(Int(drop)))
        }
        guard !piece.isEmpty else { continue }
        let room = wanted.take - received
        if Int64(piece.count) > room {
          // A part that's longer than it said, or the rest of a small whole file that isn't wanted.
          guard wanted.isWhole else { throw Failure(.tooMuch, received: received) }
          piece = Data(piece.prefix(Int(room)))
        }
        if let bandwidth { await bandwidth.take(piece.count) }
        try await deliver(piece)
        received += Int64(piece.count)
      }
      guard received == wanted.take else { throw Failure(.cutOff, received: received) }
      if wanted.isWhole {
        answer.exchange.cancel()
      } else if let extra = try await answer.exchange.next(), !extra.isEmpty {
        throw Failure(.tooMuch, received: received)
      }
      await answer.exchange.waitForDetails()
      try client.addresses.checkPeer(answer.exchange.details.peer, of: answer.host, allowsLocal: answer.isLocal)
      give(host, connection)
      return Answer(validator: answer.facts.validator, size: answer.facts.size)
    } catch let failure as Failure {
      connection.close()
      throw Failure(failure.error, retryAfter: failure.retryAfter ?? retryAfter, received: max(failure.received, received))
    } catch is CancellationError {
      connection.close()
      throw CancellationError()
    } catch let redirect as RedirectedElsewhere {
      connection.close()
      throw Failure(.unsupported(scheme: redirect.url.scheme ?? ""), received: received)
    } catch {
      connection.close()
      switch DownloadError.from(error, host: host) {
      case is CancellationError: throw CancellationError()
      case let known as DownloadError: throw Failure(known, retryAfter: retryAfter, received: received)
      case let other: throw Failure(.network(reason: other.localizedDescription), received: received)
      }
    }
  }

  /// What an answer that isn't the part means.
  static func problem(_ facts: ResponseFacts, host: String) -> Failure {
    switch facts.status {
    case 416: Failure(.wrongAnswer)
    case 429, 503: Failure(.busy, retryAfter: facts.retryAfter)
    case 404, 410: Failure(.notFound)
    case 401, 407: Failure(.needsSignIn(host: host))
    case 403: Failure(.forbidden)
    case 300..<400: Failure(.tooManyRedirects)
    default: Failure(.server(status: facts.status), retryAfter: facts.retryAfter)
    }
  }

  /// The seconds a busy script asks to wait, written as a number in the body. Only a few bytes are read, and a day is the most.
  static func waitInBody(_ exchange: Exchange) async -> TimeInterval? {
    var body = Data()
    while body.count <= 32, let chunk = try? await exchange.next() { body.append(chunk) }
    exchange.cancel()
    guard body.count <= 32, let text = String(data: body, encoding: .ascii)?.trimmingCharacters(in: .whitespacesAndNewlines),
      !text.isEmpty, text.utf8.allSatisfy({ $0 >= UInt8(ascii: "0") && $0 <= UInt8(ascii: "9") }), let seconds = Int(text)
    else { return nil }
    return TimeInterval(min(seconds, 86_400))
  }

  /// Breaks an answer off when nothing arrives for too long, or when it takes too long altogether.
  static func watch(_ exchange: Exchange, stall: Duration, deadline: Duration) async {
    let start = ContinuousClock.now
    while !Task.isCancelled {
      try? await Task.sleep(for: min(stall / 4, .seconds(1)))
      if Task.isCancelled { return }
      if exchange.idle > stall || ContinuousClock.now - start > deadline {
        exchange.fail(DownloadError.timedOut)
        return
      }
    }
  }

  private func take(_ host: String) -> Connection {
    idle.withLock { $0[host]?.popLast() } ?? client.makeConnection()
  }

  private func give(_ host: String, _ connection: Connection) {
    let perServer = limits.connectionsPerServer
    let extra = idle.withLock { pool -> Connection? in
      var list = pool[host] ?? []
      guard list.count < perServer, pool.count < 64 || pool[host] != nil else { return connection }
      list.append(connection)
      pool[host] = list
      return nil
    }
    extra?.close()
  }
}
