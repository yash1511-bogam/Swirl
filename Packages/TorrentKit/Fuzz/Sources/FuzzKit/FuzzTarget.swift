import Foundation

/// One entrance that's fed damaged input: a parser that's called directly, or an exchange with a server, a peer or a
/// session on this Mac, which takes a moment.
public struct FuzzTarget: Sendable {
  public enum Body: Sendable {
    /// Runs on the calling thread, and its coverage counts.
    case parser(@Sendable (Data) throws -> Void)
    /// Waits for things. Only an isolated one's coverage counts: nothing else runs while it does, so what it reached is
    /// what the input made it do.
    case exchange(isolated: Bool, @Sendable (Data) async throws -> Void)
  }

  public let name: String
  /// The part of Swirl it belongs to, such as "TorrentCore".
  public let area: String
  /// Longer inputs are cut to this.
  public let maxLength: Int
  /// Inputs that are known to be well formed, made in code so that they stay right when formats change.
  public let seeds: @Sendable () -> [Data]
  public let body: Body

  public init(name: String, area: String, maxLength: Int, seeds: @escaping @Sendable () -> [Data], body: Body) {
    self.name = name
    self.area = area
    self.maxLength = maxLength
    self.seeds = seeds
    self.body = body
  }

  public var isExchange: Bool {
    if case .exchange = body { true } else { false }
  }

  /// Whether new coverage tells that an input is worth keeping.
  public var usesCoverage: Bool {
    switch body {
    case .parser: true
    case .exchange(let isolated, _): isolated
    }
  }

  /// How long one input may take before it counts as hanging. Generous, so that a busy computer isn't a finding.
  public var timeoutSeconds: Int { isExchange ? 180 : 30 }

  /// Runs one input. A thrown error means that something the entrance promises didn't hold: that's a finding.
  public func execute(_ input: Data) -> Result<Void, any Error> {
    switch body {
    case .parser(let run): Result { try run(input) }
    case .exchange(_, let run): Blocking.run { try await run(input) }
    }
  }
}

/// Waits for async work on a thread that isn't one of Swift's own, which the driver's and libFuzzer's are not.
enum Blocking {
  private final class Outcome: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Result<Void, any Error> = .success(())
    func set(_ result: Result<Void, any Error>) { lock.withLock { value = result } }
    var result: Result<Void, any Error> { lock.withLock { value } }
  }

  static func run(_ body: @escaping @Sendable () async throws -> Void) -> Result<Void, any Error> {
    let outcome = Outcome()
    let done = DispatchSemaphore(value: 0)
    Task.detached(priority: .userInitiated) {
      do {
        try await body()
        outcome.set(.success(()))
      } catch {
        outcome.set(.failure(error))
      }
      done.signal()
    }
    done.wait()
    return outcome.result
  }
}
