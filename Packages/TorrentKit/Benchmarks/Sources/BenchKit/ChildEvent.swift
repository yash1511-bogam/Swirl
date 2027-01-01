import Foundation
import Synchronization

/// What a child tells the program that started it, one JSON object per line on standard output.
public struct ChildEvent: Codable, Sendable {
  public enum Kind: String, Codable, Sendable {
    /// Started, and what others need to know: the ports it listens on.
    case ready
    /// Something happened that a number is measured from, with what the process had used by then.
    case mark
    /// How far it got, now and then.
    case counter
    /// A local address to play from.
    case stream
    /// It can't go on, and why.
    case failed
    /// It's done, with its final numbers.
    case done
  }

  public var kind: Kind
  public var name: String?
  /// On `Monotonic`'s clock.
  public var time: UInt64
  public var counters: ProcessCounters?
  public var values: [String: Double]?
  public var ports: [UInt16]?
  public var text: String?

  public init(_ kind: Kind, name: String? = nil, time: UInt64 = Monotonic.now, counters: ProcessCounters? = nil, values: [String: Double]? = nil,
    ports: [UInt16]? = nil, text: String? = nil)
  {
    self.kind = kind
    self.name = name
    self.time = time
    self.counters = counters
    self.values = values
    self.ports = ports
    self.text = text
  }

  /// Longer lines aren't events of ours.
  public static let lineLimit = 1 << 20

  public static func parse(_ line: String) -> ChildEvent? {
    guard line.first == "{", line.utf8.count <= lineLimit else { return nil }
    return try? JSONDecoder().decode(ChildEvent.self, from: Data(line.utf8))
  }

  public func line() -> String {
    var clean = self
    // JSON can't carry infinity or NaN.
    clean.values = values?.filter { $0.value.isFinite }
    guard let data = try? JSONEncoder().encode(clean) else { return "{\"kind\":\"failed\",\"time\":\(time),\"text\":\"unencodable event\"}" }
    return String(decoding: data, as: UTF8.self)
  }

  private static let output = Mutex<Void>(())

  /// Writes it at once, without the buffering that standard output has when it's a pipe. Several threads may do this.
  public func emit() {
    let data = Data((line() + "\n").utf8)
    Self.output.withLock { _ in _ = try? FileHandle.standardOutput.write(contentsOf: data) }
  }
}
