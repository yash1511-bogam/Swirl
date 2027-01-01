/// Keeps the optimizer from dropping work whose result nobody looks at.
@inline(never) @_optimize(none)
public func blackHole<T>(_ value: T) {}

/// One small measurement: something the engine does very often, done again and again on its own.
public struct MicroBenchmark {
  public var name: String
  /// For a number in bytes per second as well as the time each takes.
  public var bytesPerOperation: Int?
  /// Done once before measuring, also for the work that `operation` needs every time.
  public var setUp: () -> Void
  public var operation: () -> Void

  public init(_ name: String, bytesPerOperation: Int? = nil, setUp: @escaping () -> Void = {}, operation: @escaping () -> Void) {
    self.name = name
    self.bytesPerOperation = bytesPerOperation
    self.setUp = setUp
    self.operation = operation
  }
}

public enum MicroRunner {
  public struct Options: Sendable {
    /// How many times each is measured; the median counts.
    public var samples = 15
    /// Each sample lasts at least this long, so that the clock's resolution doesn't matter.
    public var sampleSeconds = 0.05
    /// Warming up caches and the branch predictor first.
    public var warmUpSeconds = 0.2
    public init() {}
  }

  /// Measures each, one after the other on the calling thread, and returns a run for each.
  public static func run(_ benchmarks: [MicroBenchmark], options: Options = Options(), progress: (String) -> Void = { _ in }) -> [BenchRun] {
    benchmarks.map { benchmark in
      progress(benchmark.name)
      benchmark.setUp()
      let iterations = calibrate(benchmark.operation, seconds: options.sampleSeconds, warmUp: options.warmUpSeconds)
      var perOperation: [Double] = []
      for _ in 0..<max(options.samples, 1) {
        let start = Monotonic.now
        for _ in 0..<iterations { benchmark.operation() }
        perOperation.append(Monotonic.seconds(from: start, to: Monotonic.now) / Double(iterations))
      }
      let median = Stats.median(perOperation)
      var metrics = [
        BenchMetric("timePerOperation", median, unit: "s", kind: .time, better: .lower),
        BenchMetric.other("spread", (perOperation.max()! - perOperation.min()!) / max(median, 1e-12) * 100, unit: "%"),
      ]
      if let bytes = benchmark.bytesPerOperation, median > 0 { metrics.append(.speed("throughput", bytesPerSecond: Double(bytes) / median)) }
      return BenchRun(scenario: "micro." + benchmark.name, metrics: metrics, notes: ["\(iterations) operations in each of \(perOperation.count) samples"])
    }
  }

  /// How often to repeat the operation for one sample to take long enough.
  private static func calibrate(_ operation: () -> Void, seconds: Double, warmUp: Double) -> Int {
    let warmUpEnd = Monotonic.now + UInt64(warmUp * 1e9)
    var iterations = 1
    while true {
      let start = Monotonic.now
      for _ in 0..<iterations { operation() }
      let elapsed = Monotonic.seconds(from: start, to: Monotonic.now)
      if elapsed >= seconds, Monotonic.now >= warmUpEnd { return iterations }
      if iterations >= 1 << 30 { return iterations }
      // Grows quickly while it's far off, carefully near the end.
      iterations = elapsed < seconds / 8 ? iterations * 8 : max(iterations + 1, Int(Double(iterations) * seconds / max(elapsed, 1e-9) * 1.1))
    }
  }
}
