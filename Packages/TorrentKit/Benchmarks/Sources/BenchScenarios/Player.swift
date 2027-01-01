import BenchKit
import BenchSwarm
import Foundation

/// What a player saw while it played from the engine's local address.
public struct PlayerResult: Sendable, Hashable {
  /// Seconds from asking until the first byte arrived, and until enough arrived to begin.
  public var firstByte: Double?
  public var playing: Double?
  /// The same after jumping ahead.
  public var seekFirstByte: Double?
  public var seekPlaying: Double?
  /// Seconds the picture would have stood still while playing.
  public var stalled: Double = 0
  public var received: Int64 = 0
  public var problem: String?
}

/// Plays a file from the engine's stream server the way a video player does: asks from the start, waits for enough to
/// begin, plays at the film's rate, jumps ahead, and plays on. It runs in the conductor, like a player in another process.
public enum Player {
  /// The most a player keeps ahead of what it shows.
  static let ahead = 32 << 20

  public static func play(_ address: URL, size: Int64, plan: PlayerPlan) -> PlayerResult {
    var result = PlayerResult()
    guard let port = address.port, address.host == "127.0.0.1" else {
      result.problem = "The stream's address isn't on this Mac: \(address)"
      return result
    }
    let path = address.path(percentEncoded: true)
    do {
      var connection = try Connection(port: port, path: path, from: 0)
      let start = connection.asked
      try connection.readUntil(1)
      result.firstByte = Monotonic.seconds(from: start, to: connection.firstByte ?? Monotonic.now)
      try connection.readUntil(Int64(plan.buffer))
      result.playing = Monotonic.seconds(from: start, to: Monotonic.now)
      result.stalled += try play(&connection, plan: plan)
      result.received += connection.received
      connection.close()

      let target = Int64(Double(size) * plan.seekTo) / (1 << 20) * (1 << 20)
      connection = try Connection(port: port, path: path, from: target)
      let seek = connection.asked
      try connection.readUntil(1)
      result.seekFirstByte = Monotonic.seconds(from: seek, to: connection.firstByte ?? Monotonic.now)
      try connection.readUntil(min(Int64(plan.buffer), size - target))
      result.seekPlaying = Monotonic.seconds(from: seek, to: Monotonic.now)
      result.stalled += try play(&connection, plan: plan)
      result.received += connection.received
      connection.close()
    } catch {
      result.problem = String(describing: error)
    }
    return result
  }

  /// Plays for `plan.playSeconds` and returns how long it waited for data meanwhile.
  private static func play(_ connection: inout Connection, plan: PlayerPlan) throws -> Double {
    let rate = Double(max(plan.bitrate, 1))
    // Bytes shown since this connection began.
    var shown = 0.0
    var played = 0.0, stalled = 0.0
    var last = Monotonic.now
    while played < plan.playSeconds, !connection.isFinished {
      let now = Monotonic.now
      let step = Monotonic.seconds(from: last, to: now)
      last = now
      // What this moment needs either has arrived, or the picture stands still.
      if Double(connection.received) >= shown + rate * step {
        shown += rate * step
        played += step
      } else {
        stalled += step
      }
      if Double(connection.received) - shown < Double(ahead) {
        try connection.readSome()
      } else {
        Monotonic.sleep(seconds: 0.05)
      }
    }
    return stalled
  }

  public struct Problem: Error, CustomStringConvertible {
    public var description: String
  }

  /// One request with a range, read as it arrives.
  struct Connection {
    let socket: Socket
    let asked: UInt64
    private(set) var firstByte: UInt64?
    /// Bytes of the body so far.
    private(set) var received: Int64 = 0
    let length: Int64
    private var buffer = [UInt8](repeating: 0, count: 256 * 1024)

    init(port: Int, path: String, from offset: Int64) throws {
      guard let port = UInt16(exactly: port) else { throw Problem(description: "No port") }
      // A local of its own, because the reads below come before every property has its value.
      let socket = try Socket.connect(port: port)
      self.socket = socket
      socket.setReadTimeout(seconds: 0.05)
      asked = Monotonic.now
      let request = "GET \(path) HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nRange: bytes=\(offset)-\r\nConnection: close\r\n\r\n"
      guard socket.send(Array(request.utf8)) else { throw Problem(description: "The stream server didn't take the request") }
      // The header, then whatever of the body came with it.
      var header: [UInt8] = []
      var chunk = [UInt8](repeating: 0, count: 64 * 1024)
      let deadline = Monotonic.now + 150_000_000_000
      var leftover: [UInt8] = []
      while true {
        guard header.count < 16 * 1024, Monotonic.now < deadline else { throw Problem(description: "The stream server sent no header") }
        let count = chunk.withUnsafeMutableBytes { socket.receive(into: $0) }
        if count == 0 { throw Problem(description: "The stream server closed the connection") }
        if count < 0 { continue }
        header += chunk[0..<count]
        if let end = Self.headerEnd(header) {
          leftover = Array(header[end...])
          header = Array(header[..<end])
          break
        }
      }
      let text = String(decoding: header, as: UTF8.self)
      guard text.hasPrefix("HTTP/1.1 206") || text.hasPrefix("HTTP/1.1 200") else {
        throw Problem(description: "The stream server answered “\(text.split(separator: "\r\n").first ?? "")”")
      }
      let lengthLine = text.split(separator: "\r\n").first { $0.lowercased().hasPrefix("content-length:") }
      length = lengthLine.flatMap { Int64($0.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces)) } ?? .max
      if !leftover.isEmpty {
        firstByte = Monotonic.now
        received = Int64(leftover.count)
      }
    }

    static func headerEnd(_ bytes: [UInt8]) -> Int? {
      guard bytes.count >= 4 else { return nil }
      for index in 0...(bytes.count - 4) where bytes[index] == 13 && bytes[index + 1] == 10 && bytes[index + 2] == 13 && bytes[index + 3] == 10 {
        return index + 4
      }
      return nil
    }

    var isFinished: Bool { received >= length }

    /// Whatever arrives within a twentieth of a second.
    mutating func readSome() throws {
      let socket = self.socket
      let count = buffer.withUnsafeMutableBytes { socket.receive(into: $0) }
      if count == 0 {
        if received < length { throw Problem(description: "The stream ended after \(received) bytes") }
        return
      }
      guard count > 0 else { return }
      if firstByte == nil { firstByte = Monotonic.now }
      received += Int64(count)
    }

    /// Reads until `bytes` of the body arrived. The engine waits up to two minutes for a piece, and so does this.
    mutating func readUntil(_ bytes: Int64) throws {
      let deadline = Monotonic.now + 130_000_000_000
      while received < min(bytes, length) {
        guard Monotonic.now < deadline else { throw Problem(description: "Only \(received) bytes arrived in two minutes") }
        try readSome()
      }
    }

    func close() { socket.close() }
  }
}
