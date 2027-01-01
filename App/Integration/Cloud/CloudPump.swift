import CloudStorage
import Foundation

/// Moves bytes from a program's output to the cloud, no faster than the cloud takes them.
enum CloudPump {
  /// How much is read at a time. It's counted in the app's memory before it's read.
  private static let chunk = 262_144

  /// Returns how many there were.
  /// - Parameter afterEach: Called once the writer has taken each step, such as for noting how far it got.
  static func send(_ file: FileHandle, to writer: any CloudWriter, afterEach: @Sendable () async -> Void = {}) async throws -> Int64 {
    let descriptor = file.fileDescriptor
    let reading = try await CloudMemoryScope.shared?.open(need: chunk)
    defer { reading?.close() }
    var total: Int64 = 0
    while true {
      try Task.checkCancellation()
      // Counted as a whole, also if less arrives: that goes back once the writer lets go of the hold.
      let hold = try await room(in: reading)
      let data = try await read(descriptor)
      if data.isEmpty {
        hold?.release(.max)
        return total
      }
      if let hold { try await writer.write(data, counted: hold) } else { try await writer.write(data) }
      total += Int64(data.count)
      await afterEach()
    }
  }

  private static func room(in reading: (any CloudMemoryAccount)?) async throws -> (any CloudMemoryHold)? {
    guard let reading else { return nil }
    if let hold = await reading.hold(chunk) { return hold }
    try Task.checkCancellation()
    throw CloudError.notEnoughMemory(Int64(chunk))
  }

  /// Waiting for a program holds up a thread, so it isn't one of the few that Swift's tasks share.
  private static let queue = DispatchQueue(label: "Swirl.cloud-pump", qos: .utility, attributes: .concurrent)

  private static func read(_ descriptor: Int32) async throws -> Data {
    try await withCheckedThrowingContinuation { continuation in
      queue.async {
        var data = Data(count: chunk)
        let count = data.withUnsafeMutableBytes { systemRead(descriptor, $0.baseAddress, $0.count) }
        if count < 0 {
          continuation.resume(throwing: POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO))
        } else {
          continuation.resume(returning: data.prefix(count))
        }
      }
    }
  }
}

/// The system's `read`, which the method above hides.
private func systemRead(_ descriptor: Int32, _ bytes: UnsafeMutableRawPointer?, _ count: Int) -> Int { read(descriptor, bytes!, count) }
