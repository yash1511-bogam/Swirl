import DownloadKit
import Foundation
import TorrentCore

/// What one connection of a web seed is asked to do next.
enum WebSeedJob: Sendable {
  case fetch(WebSeedPlan)
  /// Nothing to load now: it asks again after this long.
  case pause(Duration)
}

/// One stretch from one web seed: its blocks, which follow each other, and the requests that bring their bytes, in order.
struct WebSeedPlan: Sendable {
  enum Part: Sendable {
    /// Bytes of one file, from a server that has the torrent's files (BEP 19).
    case file(index: Int, url: URL, range: Range<Int64>, size: Int64, validator: DownloadValidator?)
    /// Padding between files (BEP 47), which is zeros and never asked for.
    case zeros(Int)
    /// A piece or a part of one, from a script (BEP 17): exactly this many bytes.
    case script(url: URL, length: Int)
  }

  var key: PeerKey
  var blocks: [BlockRequest]
  var parts: [Part]
  /// The person gave the address themselves, so it may be in the same network.
  var allowsLocal: Bool
  var memory: TransferMemory

  var bytes: Int { blocks.reduce(0) { $0 + $1.length } }

  /// What a connection holds in memory while it loads: what a script answers at once, or a buffer for the blocks that
  /// pass through on their way to the disk.
  var memoryNeed: Int {
    let script = parts.reduce(0) { most, part in
      if case .script(_, let length) = part { return max(most, length) }
      return most
    }
    return max(script, min(bytes, WebSeedRules.buffer))
  }
}

/// How a stretch went, and what the servers said about their files.
struct WebSeedResult: Sendable {
  enum Outcome: Sendable {
    case done
    /// No more of it was wanted, or the transfer stopped.
    case stopped
    /// The route doesn't let web seeds go now.
    case unreachable(String)
    case failed(WebRangeLoader.Failure, file: Int?)
  }

  var outcome: Outcome
  var validators: [Int: DownloadValidator] = [:]
}

/// What the controller makes of each block that arrives.
enum WebSeedReceipt: Sendable {
  case used
  /// Nobody waits for it anymore, such as when a peer was quicker.
  case unwanted
  /// No more from this stretch.
  case stop
}

/// Cuts what arrives into the stretch's blocks.
struct BlockCutter {
  let blocks: [BlockRequest]
  private(set) var next = 0
  private var buffer = Data()
  private var start = 0

  init(_ blocks: [BlockRequest]) { self.blocks = blocks }

  var isComplete: Bool { next >= blocks.count }

  /// The blocks that are complete with `chunk`. False in `fits` if more came than the stretch has.
  mutating func take(_ chunk: Data) -> (blocks: [(BlockRequest, Data)], fits: Bool) {
    buffer.append(chunk)
    var done: [(BlockRequest, Data)] = []
    while next < blocks.count, buffer.count - start >= blocks[next].length {
      let block = blocks[next]
      let begin = buffer.startIndex + start
      done.append((block, Data(buffer[begin..<begin + block.length])))
      start += block.length
      next += 1
    }
    // What was handed over is let go of now and then, so the buffer stays small.
    if start >= 64 << 10 || start == buffer.count {
      buffer = Data(buffer.dropFirst(start))
      start = 0
    }
    return (done, !(isComplete && buffer.count > start))
  }
}

/// A connection of a web seed: it asks its controller for a stretch, loads it, hands its blocks over as they come, and says
/// how it went, until the controller has nothing more for it.
enum WebSeedFetch {
  static func run(_ controller: TorrentController, key: PeerKey, connection: Int, loaders: WebSeedLoaders) async {
    weak let controller = controller
    while !Task.isCancelled, let owner = controller {
      guard let job = await owner.webSeedJob(key, connection: connection) else { break }
      switch job {
      case .pause(let duration):
        try? await Task.sleep(for: duration)
      case .fetch(let plan):
        let result = await perform(plan, loaders: loaders) { [weak owner] block, data in
          await owner?.receiveWebSeedBlock(key, block, data) ?? .stop
        }
        await controller?.webSeedFetched(key, connection: connection, plan: plan, result: result)
      }
    }
    await controller?.webSeedConnectionEnded(key, connection: connection)
  }

  /// Loads one stretch.
  static func perform(
    _ plan: WebSeedPlan, loaders: WebSeedLoaders, deliver: @escaping @Sendable (BlockRequest, Data) async -> WebSeedReceipt
  ) async -> WebSeedResult {
    let loader: WebRangeLoader
    do {
      loader = try await loaders.loader()
    } catch is CancellationError {
      return WebSeedResult(outcome: .stopped)
    } catch {
      return WebSeedResult(outcome: .unreachable(error.localizedDescription))
    }
    // Room for what's on its way, in the transfer's memory, as for everything else that waits.
    guard let hold = await plan.memory.take(plan.memoryNeed, as: .webSeeds) else { return WebSeedResult(outcome: .stopped) }
    defer { hold.release() }
    var cutter = BlockCutter(plan.blocks)
    var validators: [Int: DownloadValidator] = [:]
    var unwanted = 0
    var stopped = false
    var file: Int?
    /// Hands over the blocks that are complete, and throws once no more are wanted.
    func hand(_ chunk: Data) async throws {
      let (blocks, fits) = cutter.take(chunk)
      for (block, data) in blocks {
        switch await deliver(block, data) {
        case .used: unwanted = 0
        case .unwanted:
          unwanted += 1
          if unwanted >= WebSeedRules.unwantedInARow { stopped = true }
        case .stop: stopped = true
        }
        if stopped { throw CancellationError() }
      }
      guard fits else { throw WebRangeLoader.Failure(.tooMuch) }
    }
    do {
      for part in plan.parts {
        try Task.checkCancellation()
        switch part {
        case .zeros(let count):
          file = nil
          var left = count
          while left > 0 {
            let step = min(left, 64 << 10)
            try await hand(Data(count: step))
            left -= step
          }
        case .file(let index, let url, let range, let size, let validator):
          file = index
          let answer = try await loader.stream(range, of: url, size: size, validator: validator, allowsLocal: plan.allowsLocal) { chunk in
            try await hand(chunk)
          }
          if let validator = answer.validator { validators[index] = validator }
        case .script(let url, let length):
          file = nil
          let answer = try await loader.loadWhole(url, length: length, allowsLocal: plan.allowsLocal)
          try await hand(answer.data)
        }
      }
      guard cutter.isComplete else { return WebSeedResult(outcome: .failed(WebRangeLoader.Failure(.cutOff), file: file), validators: validators) }
      return WebSeedResult(outcome: .done, validators: validators)
    } catch {
      // A stop that `hand` asked for comes back as a cancellation, which the loader passes on as it is.
      if stopped || Task.isCancelled || error is CancellationError { return WebSeedResult(outcome: .stopped, validators: validators) }
      let failure = error as? WebRangeLoader.Failure ?? WebRangeLoader.Failure(.network(reason: error.localizedDescription))
      return WebSeedResult(outcome: .failed(failure, file: file), validators: validators)
    }
  }
}
