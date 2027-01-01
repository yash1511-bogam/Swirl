import Darwin

/// One clock for every process of a measurement, so that what the simulated peers see and what the engine does can be put on
/// one line.
public enum Monotonic {
  /// Nanoseconds since this Mac started, the same in every process. It doesn't count time asleep, and nothing measured
  /// should take place while the Mac sleeps.
  public static var now: UInt64 { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) }

  /// The size of a tick of the system's absolute clock, which some of the kernel's counters use.
  private static let timebase: (numer: UInt64, denom: UInt64) = {
    var info = mach_timebase_info_data_t()
    _ = mach_timebase_info(&info)
    guard info.denom != 0 else { return (1, 1) }
    return (UInt64(info.numer), UInt64(info.denom))
  }()

  /// Ticks of the absolute clock in nanoseconds. On Apple silicon a tick is 41⅔ ns.
  public static func nanoseconds(fromTicks ticks: UInt64) -> UInt64 {
    let (high, low) = ticks.multipliedFullWidth(by: timebase.numer)
    // A tick count large enough to overflow would be centuries of uptime.
    guard high == 0 else { return .max }
    return low / timebase.denom
  }

  public static func seconds(_ nanoseconds: UInt64) -> Double { Double(nanoseconds) / 1e9 }

  /// Seconds from `start` to `end`, or 0 if they're the wrong way round.
  public static func seconds(from start: UInt64, to end: UInt64) -> Double { end > start ? Double(end - start) / 1e9 : 0 }

  /// Waits without using the processor, also outside Swift concurrency.
  public static func sleep(seconds: Double) {
    guard seconds > 0 else { return }
    var request = timespec(tv_sec: Int(seconds), tv_nsec: Int((seconds - Double(Int(seconds))) * 1e9))
    var remaining = timespec()
    while nanosleep(&request, &remaining) == -1, errno == EINTR { request = remaining }
  }
}
