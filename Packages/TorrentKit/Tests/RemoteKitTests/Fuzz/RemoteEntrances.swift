import Foundation
@testable import RemoteKit

/// RemoteKit's entrances for the attack tests: frames and messages as they arrive on the encrypted connection of the remote
/// control. Packages/TorrentKit/Fuzz links this file, and FuzzRegressionTests replays what once broke one of them, so both
/// run the same code.
enum RemoteFuzz {
  typealias Parser = (name: String, maxLength: Int, seeds: @Sendable () -> [Data], run: @Sendable (Data) throws -> Void)

  struct Violation: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
  }

  static let parsers: [Parser] = [
    ("remote-frames", 1 << 16, { frameSeeds }, { try frames($0) }),
    ("remote-pairing", 1 << 12, { pairingSeeds }, { try pairing($0) }),
    ("web-guard", 1 << 12, { guardSeeds }, { try webGuard($0) }),
    ("redaction", 1 << 14, { redactionSeeds }, { try redaction($0) }),
    ("mdns", 1 << 14, { mdnsSeeds }, { try multicastDNS($0) }),
  ]

  /// Bytes in reads of the sizes the input's first byte sets, through a FrameReader with a small limit. Every message it
  /// gives out was one frame, no larger than the limit, and it keeps no more than one frame and the last read. Messages
  /// that read as JSON read the same once written, and merge as patches.
  static func frames(_ input: Data) throws {
    guard let setup = input.first else { return }
    let limit = 64 + Int(setup) * 16, step = 1 + Int(setup % 7) * 13
    var reader = FrameReader(limit: limit), messages: [Data] = []
    var rest = Data(input.dropFirst())
    while !rest.isEmpty {
      let part = Data(rest.prefix(step))
      rest = Data(rest.dropFirst(part.count))
      do {
        try reader.append(part)
        while let message = try reader.next() { messages.append(message) }
      } catch {
        break
      }
      guard reader.buffered <= limit + 5 + part.count else { throw Violation("the reader keeps \(reader.buffered) bytes with a limit of \(limit)") }
    }
    for message in messages {
      guard message.count <= limit else { throw Violation("a message of \(message.count) bytes came through a limit of \(limit)") }
      guard let value = try? JSONValue(parsing: message) else { continue }
      guard (try? JSONValue(parsing: value.serialized)) == value else { throw Violation("a message doesn't read the same once written") }
      _ = MergePatch.apply(value, to: value)
      _ = MergePatch.diff(from: value, to: MergePatch.apply(value, to: ["a": 1]))
    }
  }

  private static var frameSeeds: [Data] {
    let hello: JSONValue = ["type": "hello", "version": 1, "rights": ["read", "control"], "patch": ["a": .null, "b": ["c": 2.5]]]
    return [
      Data([4]) + Frame.encode(hello) + Frame.encode(Data([9, 9]), kind: 7) + Frame.encode(Data("{\"type\":\"ping\"}".utf8)),
      Data([0]) + Data([0, 0, 0, 0]), Data([1]) + Data([0, 0, 0xFF, 0xFF, 1]) + Data(repeating: 0x7B, count: 40),
      Data([200]) + Frame.encode(Data("[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[1]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]".utf8)),
    ]
  }
}
