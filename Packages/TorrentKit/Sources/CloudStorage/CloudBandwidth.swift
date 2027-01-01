import Foundation

/// What everything this device sends to the cloud shares on its way there: the limit for uploads to the cloud, which the
/// torrent engine keeps, so that it holds for transfers, uploaded files, copies, folders kept in step and videos together
///. CloudStorage doesn't know the engine, so the app hands it over as this.
public protocol CloudBandwidth: Sendable {
  /// Waits until `bytes` more may be sent, and counts them. Returns at once when there's no limit.
  func take(_ bytes: Int) async
}

extension CloudWriter {
  /// The same writer, whose bytes take their turn within `bandwidth` before they go to it. Nil leaves it as it is.
  public func limited(by bandwidth: (any CloudBandwidth)?) -> any CloudWriter {
    guard let bandwidth else { return self }
    return LimitedWriter(writer: self, bandwidth: bandwidth)
  }
}

/// Counts bytes against a limit before they go on to the service's writer, as the engine does with a transfer's bytes before
/// its sink gets them. The writer still sends its parts as fast as the service takes them, so the limit holds for what's
/// sent over time, and how much waits in memory stays the writer's own.
struct LimitedWriter: CloudWriter {
  let writer: any CloudWriter
  let bandwidth: any CloudBandwidth

  var start: Int64 { get async { await writer.start } }
  var memoryNeed: Int { writer.memoryNeed }
  var receipt: CloudReceipt? { get async { await writer.receipt } }

  func write(_ data: Data) async throws {
    await bandwidth.take(data.count)
    try Task.checkCancellation()
    try await writer.write(data)
  }

  func write(_ data: Data, counted hold: any CloudMemoryHold) async throws {
    await bandwidth.take(data.count)
    do { try Task.checkCancellation() } catch {
      hold.release(.max)
      throw error
    }
    try await writer.write(data, counted: hold)
  }

  func finish() async throws { try await writer.finish() }
  func cancel() async { await writer.cancel() }
  func checkpoint() async -> CloudCheckpoint? { await writer.checkpoint() }
}
