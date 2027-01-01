#if canImport(Darwin)
import Darwin
#endif
import Foundation
import Synchronization

/// How many conversions a host runs at once for all its devices together, such as the Mac's (App/Integration/Remote/
/// MacConverter.swift). A device's own limit is `RemoteConversions.perDevice`.
public final class RemoteConversionPlaces: Sendable {
  public let limit: Int
  private let taken = Mutex(0)

  public init(limit: Int) { self.limit = max(limit, 0) }

  /// Takes a place, or says that there's none left.
  public func take() -> Bool {
    taken.withLock { count in
      guard count < limit else { return false }
      count += 1
      return true
    }
  }

  public func give() { taken.withLock { $0 = max($0 - 1, 0) } }

  public var count: Int { taken.withLock { $0 } }
}

#if canImport(Darwin)
/// One conversion by a program that writes into a pipe, such as FFmpeg in the Mac's media service. Reading waits for the
/// program, so it runs on a queue of its own, and it looks every quarter of a second whether the conversion was stopped, so that
/// a program that hangs can't hold it. Stopping tells the host once (`ending`), which ends the program and frees its place.
public final class PipedConversionRun: RemoteConverterRun {
  /// A pipe holds at most this much at a time.
  static let largestRead = 64 << 10
  /// In milliseconds.
  static let wait: Int32 = 250

  private let output: FileHandle
  /// Taken once, so that nothing asks the handle for it after it's closed.
  private let descriptor: Int32
  private let film: Double?
  private let ending: @Sendable () async -> Void
  private let queue = DispatchQueue(label: "Swirl.remote-conversion", qos: .userInitiated)
  private let isStopped = Mutex(false)
  private let stopping = Mutex<Task<Void, Never>?>(nil)

  /// - Parameters:
  ///   - output: What the program writes, which this closes once it's stopped.
  ///   - length: The film's whole length in seconds, when the host knows it.
  ///   - ending: Ends the program and frees its place.
  public init(output: FileHandle, length: Double?, ending: @escaping @Sendable () async -> Void) {
    self.output = output
    descriptor = output.fileDescriptor
    film = length
    self.ending = ending
  }

  public func read() async -> Data? {
    await withCheckedContinuation { (continuation: CheckedContinuation<Data?, Never>) in
      queue.async { [self] in continuation.resume(returning: next()) }
    }
  }

  public func length() async -> Double? { film }

  /// Whoever asks again, such as the conversion after the program ended by itself, waits for the same.
  public func stop() async {
    let task = stopping.withLock { current -> Task<Void, Never> in
      if let current { return current }
      isStopped.withLock { $0 = true }
      let made = Task { [output, queue, ending] in
        await ending()
        // After a read that still waits, which sees within a quarter of a second that it's stopped.
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
          queue.async {
            try? output.close()
            done.resume()
          }
        }
      }
      current = made
      return made
    }
    await task.value
  }

  /// On its queue: the next bytes, or nil at the program's end and once it's stopped.
  private func next() -> Data? {
    var buffer = [UInt8](repeating: 0, count: Self.largestRead)
    while !isStopped.withLock({ $0 }) {
      var watched = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
      let ready = poll(&watched, 1, Self.wait)
      if ready < 0, errno == EINTR { continue }
      guard ready >= 0 else { return nil }
      guard ready > 0 else { continue }
      let count = buffer.withUnsafeMutableBytes { Darwin.read(descriptor, $0.baseAddress, $0.count) }
      if count < 0, errno == EINTR || errno == EAGAIN { continue }
      return count > 0 ? Data(buffer[..<count]) : nil
    }
    return nil
  }
}
#endif
