import Foundation
import Network

/// The Test in the privacy settings: how long it takes to connect the way the route says, the address others see, and
/// whether UDP goes through. It asks servers that aren't Swirl's (`Targets`), so it only runs when the person asks for it.
public enum RouteProbe {
  public struct Targets: Sendable, Hashable {
    /// Answers a plain HTTP request with the address it came from, as text.
    public var addressEcho: URL
    /// A STUN server (RFC 8489), which says where a datagram came from.
    public var stunHost: String
    public var stunPort: UInt16

    public init(addressEcho: URL, stunHost: String, stunPort: UInt16) {
      self.addressEcho = addressEcho
      self.stunHost = stunHost
      self.stunPort = stunPort
    }

    public static let standard = Targets(addressEcho: URL(string: "http://icanhazip.com/")!, stunHost: "stun.cloudflare.com", stunPort: 3478)
  }

  public enum UDPResult: Sendable, Hashable {
    /// With the address the STUN server saw, if it said one.
    case works(NumericAddress?)
    /// The proxy said no. What needs UDP is off now.
    case refused
    /// UDP doesn't go this way at all.
    case off(RouteOff)
    case noAnswer
    case failed(String)
  }

  public struct Report: Sendable, Hashable {
    /// From asking to being connected, the proxy's own handshake included.
    public var delay: Duration?
    /// What the echo server saw: the address others see.
    public var address: NumericAddress?
    public var udp: UDPResult
    /// Why connecting didn't work, in words people can read.
    public var problem: String?
  }

  public static func run(for kind: TrafficKind, router: NetworkRouter = .shared, targets: Targets = .standard) async -> Report {
    var report = Report(delay: nil, address: nil, udp: .noAnswer, problem: nil)
    do {
      let (delay, address) = try await connection(kind, router: router, echo: targets.addressEcho)
      report.delay = delay
      report.address = address
    } catch {
      report.problem = describe(error)
    }
    report.udp = await datagrams(kind, router: router, targets: targets)
    return report
  }

  static func describe(_ error: any Error) -> String { (error as? any LocalizedError)?.errorDescription ?? String(describing: error) }

  /// Connects to the echo server the way the route says, and asks it what it saw.
  static func connection(_ kind: TrafficKind, router: NetworkRouter, echo: URL) async throws -> (Duration, NumericAddress?) {
    guard echo.scheme?.lowercased() == "http", let name = echo.host(), let host = RouteHost(name) else { throw RouteError.badDestination }
    let port = UInt16(exactly: echo.port ?? 80) ?? 80
    let started = ContinuousClock.now
    let stream = try await router.connect(kind, to: host.description, port: port, timeout: .seconds(15), waitingAtMost: .seconds(5))
    let delay = ContinuousClock.now - started
    defer { stream.close() }
    let path = URLComponents(url: echo, resolvingAgainstBaseURL: false)?.percentEncodedPath ?? ""
    let request = "GET \(path.isEmpty ? "/" : path) HTTP/1.1\r\nHost: \(host.authority(port))\r\nAccept: text/plain\r\nConnection: close\r\n\r\n"
    try await stream.send(Data(request.utf8))
    let body = try await withDeadline(.seconds(15), closing: stream, timeout: RouteError.timedOut) { () async throws -> Data in
      let answer = try await HTTPHead.read(from: stream, limit: 16_384)
      guard answer.head.status == 200 else { throw RouteError.failed("HTTP \(answer.head.status ?? 0)") }
      return try await HTTPHead.readBody(answer.head, after: answer.rest, from: stream, limit: 1_024)
    }
    return (delay, NumericAddress(String(decoding: body, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)))
  }

  /// Asks the STUN server the way UDP goes: through the proxy's association, or straight there, bound if it has to be.
  static func datagrams(_ kind: TrafficKind, router: NetworkRouter, targets: Targets) async -> UDPResult {
    guard let host = RouteHost(targets.stunHost), targets.stunPort != 0 else { return .failed(describe(RouteError.badDestination)) }
    let decision = router.decide(for: kind, host: host, transport: .udp)
    let id = STUN.newID()
    let (answers, continuation) = AsyncStream.makeStream(of: Data.self, bufferingPolicy: .bufferingNewest(8))
    switch decision {
    case .off(let why):
      return .off(why)
    case .waiting(let why):
      return .failed(why.description)
    case .proxy(let proxy):
      let association: ProxyDatagrams
      do {
        association = try await ProxyDatagrams.open(proxy, router: router) { payload, _, _ in continuation.yield(payload) }
      } catch RouteError.proxy(.udpRefused) {
        return .refused
      } catch {
        return .failed(describe(error))
      }
      defer { association.close() }
      return await ask(id: id, answers: answers, finish: continuation) { association.send(STUN.request(id: id), to: host, port: targets.stunPort) }
    case .direct, .interface:
      let parameters = NWParameters.udp
      if let binding = decision.binding, !binding.apply(to: parameters) { return .failed(describe(RouteError.cantBind(binding.name))) }
      let socket = NWConnection(host: NWEndpoint.Host(host.description), port: NWEndpoint.Port(rawValue: targets.stunPort) ?? .any, using: parameters)
      socket.start(queue: DispatchQueue(label: "Swirl.route.probe", qos: .utility))
      defer { socket.cancel() }
      pump(socket, into: continuation)
      return await ask(id: id, answers: answers, finish: continuation) {
        socket.send(content: STUN.request(id: id), completion: .idempotent)
      }
    }
  }

  private static func pump(_ socket: NWConnection, into continuation: AsyncStream<Data>.Continuation) {
    socket.receiveMessage { data, _, _, error in
      if let data, !data.isEmpty { continuation.yield(data) }
      if error == nil { pump(socket, into: continuation) } else { continuation.finish() }
    }
  }

  /// Asks three times, a second apart, and takes the first answer to this request within four seconds.
  private static func ask(
    id: [UInt8], answers: AsyncStream<Data>, finish: AsyncStream<Data>.Continuation, send: @escaping @Sendable () -> Void
  ) async -> UDPResult {
    let asking = Task {
      for _ in 0..<3 {
        send()
        guard (try? await Task.sleep(for: .seconds(1))) != nil else { return }
      }
      try? await Task.sleep(for: .seconds(1))
      finish.finish()
    }
    defer {
      asking.cancel()
      finish.finish()
    }
    for await data in answers {
      if let found = STUN.mappedAddress(in: data, id: id) { return .works(found.address) }
    }
    return .noAnswer
  }
}
