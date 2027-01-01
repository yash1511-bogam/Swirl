import Foundation

/// What the code that an input ran through looks like, from the counters that `-sanitize-coverage=inline-8bit-counters` puts
/// on every edge. Xcode's toolchain can make them, although it has no libFuzzer, so the built-in driver learns from them
/// too: an input that reaches something new is kept.
///
/// libFuzzer brings its own, so SWIRL_SANCOV and SWIRL_LIBFUZZER are never set together.
enum Coverage {
  /// Where the instrumented code keeps its counters. Filled before `main`, while there's only one thread.
  nonisolated(unsafe) static var regions: [(start: UnsafeMutablePointer<UInt8>, count: Int)] = []

  static var isAvailable: Bool { !regions.isEmpty }
  static var counterCount: Int { regions.reduce(0) { $0 + $1.count } }

  static func reset() {
    for region in regions { region.start.update(repeating: 0, count: region.count) }
  }

  /// Which hit counts have been seen for each counter, the way libFuzzer groups them: 1, 2, 3, 4–7, 8–15, 16–31, 32–127,
  /// 128 and more.
  struct Map {
    private var seen: [UInt8]
    private(set) var features = 0

    init() { seen = Array(repeating: 0, count: Coverage.counterCount) }

    private static func bucket(_ count: UInt8) -> UInt8 {
      switch count {
      case 1: 1
      case 2: 2
      case 3: 4
      case 4...7: 8
      case 8...15: 16
      case 16...31: 32
      case 32...127: 64
      default: 128
      }
    }

    /// Folds in the counters of the input that just ran, and says how many of its features are new.
    mutating func collect() -> Int {
      var new = 0, offset = 0
      seen.withUnsafeMutableBufferPointer { seen in
        for region in Coverage.regions {
          let raw = UnsafeRawPointer(region.start)
          var index = 0
          while index < region.count {
            // Most counters are zero, so they're skipped eight at a time.
            if index + 8 <= region.count, raw.loadUnaligned(fromByteOffset: index, as: UInt64.self) == 0 {
              index += 8
              continue
            }
            let count = region.start[index]
            if count != 0 {
              let bit = Self.bucket(count)
              if seen[offset + index] & bit == 0 {
                seen[offset + index] |= bit
                new += 1
              }
            }
            index += 1
          }
          offset += region.count
        }
      }
      features += new
      return new
    }
  }
}

#if SWIRL_SANCOV
/// Called by every instrumented module as it's loaded.
@_cdecl("__sanitizer_cov_8bit_counters_init")
public func swirlFuzzCountersInit(_ start: UnsafeMutablePointer<UInt8>?, _ end: UnsafeMutablePointer<UInt8>?) {
  guard let start, let end, end > start, !Coverage.regions.contains(where: { $0.start == start }) else { return }
  Coverage.regions.append((start, end - start))
}

/// Only libFuzzer needs the table of places, but a build that asks for one also calls this.
@_cdecl("__sanitizer_cov_pcs_init")
public func swirlFuzzPlacesInit(_ start: UnsafePointer<UInt>?, _ end: UnsafePointer<UInt>?) {}
#endif
