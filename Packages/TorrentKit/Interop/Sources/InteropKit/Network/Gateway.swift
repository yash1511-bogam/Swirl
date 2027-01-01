import Foundation

/// The gateway's own interface (Network/images/relay/relay.py): relays that a cell makes, its deliberate errors, and
/// what went through.
public struct Gateway: Sendable {
  public enum Side: Sendable {
    /// Listens on the published ports, for the driver and for Swirl on the Mac.
    case door
    /// Listens on the gateway's addresses inside the network.
    case inside
  }

  public struct Relay: Sendable, Codable, Hashable {
    public var key: String
    public var port: Int
    public var target: String
    public var corrupt: String?
    public var connections: Int?
    public var towardTarget: Int64?
    public var fromTarget: Int64?
    public var corrupted: Int?
    public var failures: Int?
  }

  let base: URL
  let http: HTTPClient

  public init(host: String = "127.0.0.1", port: UInt16 = Addresses.controlPort, http: HTTPClient = HTTPClient(timeout: 15)) {
    base = URL(string: "http://\(host):\(port)")!
    self.http = http
  }

  func request(_ method: String, _ path: String, _ body: [String: Any]? = nil) async throws -> [String: Any] {
    let response = try await http.send(
      base.appending(path: path), method: method, headers: ["Content-Type": "application/json"], body: try body.map { try JSON.data($0) },
      limit: 1 << 20)
    let object = try JSON.object(response.body)
    guard response.status == 200 else { throw InteropError.setup("Gateway \(path): \(JSON.string(object["error"]) ?? "HTTP \(response.status)")") }
    return object
  }

  public func waitUntilReady(timeout: Duration) async throws {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
      if (try? await request("GET", "relays")) != nil { return }
      try await Task.sleep(for: .milliseconds(500))
    }
    throw InteropError.timedOut("the gateway on port \(Addresses.controlPort)")
  }

  /// Which end of a relay Swirl is at. `corrupt` changes what comes from there.
  public enum SwirlEnd: String, Sendable {
    /// Swirl connects to the relay.
    case listener
    /// The relay leads to Swirl: its face, for peers that connect to it.
    case target
  }

  /// Makes or replaces a TCP relay.
  /// - Parameter udp: Datagrams instead of connections, such as uTP's. Each sender gets a socket of its own toward the target,
  ///   and nothing is changed on the way.
  public func relay(port: UInt16, to target: String, listen: Side, swirl: SwirlEnd, corrupt: Corruption = .none, udp: Bool = false) async throws {
    _ = try await request(
      "PUT", "relays",
      [
        "port": Int(port), "target": target, "corrupt": corrupt.rawValue, "listen": listen == .inside ? "inside" : "door", "swirl": swirl.rawValue,
        "protocol": udp ? "udp" : "tcp",
      ])
  }

  /// Removes what a cell made on a port, with its connections.
  public func remove(port: UInt16) async throws { _ = try await request("DELETE", "relays/\(port)") }

  /// Back to the relays of gateway.json, which closes every connection of the ones the cells made.
  public func reset() async throws { _ = try await request("POST", "reset") }

  /// Resets every connection through a port at once.
  public func sever(port: UInt16) async throws { _ = try await request("POST", "sever/\(port)") }

  public func relays() async throws -> [Relay] {
    let object = try await request("GET", "relays")
    let data = try JSON.data(object["relays"] ?? [Any]())
    return try JSONDecoder().decode([Relay].self, from: data)
  }
}
