import Darwin
import Foundation
import Synchronization

/// What a process has used so far, as the kernel counts it. Read from outside, so measuring costs the measured process nothing.
public struct ProcessCounters: Codable, Sendable, Hashable {
  /// When it was read, on `Monotonic`'s clock.
  public var time: UInt64
  /// Processor time in user and system mode, in seconds.
  public var cpu: Double
  /// The memory the system charges the process for right now: what's resident and compressed, without shared libraries.
  /// It's what Activity Monitor calls Memory.
  public var footprint: UInt64
  /// The most `footprint` ever was in this process's life.
  public var peakFootprint: UInt64
  /// Bytes that really went to or came from a disk, not the system's cache.
  public var diskRead: UInt64
  public var diskWritten: UInt64
  /// Bytes the process wrote, whether or not they reached a disk yet.
  public var logicalWrites: UInt64
  /// How often the processor was woken for this process: what keeps a Mac or phone from saving energy while idle.
  public var wakeups: UInt64
  public var instructions: UInt64
  public var cycles: UInt64
  /// The energy the system attributes to the process, in nanojoules, where it says.
  public var energy: UInt64
  public var threads: Int
  public var openFiles: Int
  /// When the process started, on `Monotonic`'s clock.
  public var started: UInt64

  /// Nil if the process is gone, or belongs to someone else.
  public static func read(_ pid: pid_t) -> ProcessCounters? {
    let time = Monotonic.now
    var usage = rusage_info_v4()
    let status = withUnsafeMutablePointer(to: &usage) { pointer in
      pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V4, $0) }
    }
    guard status == 0 else { return nil }
    var task = proc_taskinfo()
    let size = Int32(MemoryLayout<proc_taskinfo>.size)
    let threads = proc_pidinfo(pid, PROC_PIDTASKINFO, 0, &task, size) == size ? Int(task.pti_threadnum) : 0
    return ProcessCounters(
      time: time,
      cpu: Monotonic.seconds(Monotonic.nanoseconds(fromTicks: usage.ri_user_time) + Monotonic.nanoseconds(fromTicks: usage.ri_system_time)),
      footprint: usage.ri_phys_footprint, peakFootprint: usage.ri_lifetime_max_phys_footprint, diskRead: usage.ri_diskio_bytesread,
      diskWritten: usage.ri_diskio_byteswritten, logicalWrites: usage.ri_logical_writes,
      wakeups: usage.ri_pkg_idle_wkups + usage.ri_interrupt_wkups, instructions: usage.ri_instructions, cycles: usage.ri_cycles,
      energy: usage.ri_billed_energy, threads: threads, openFiles: openFiles(pid),
      started: Monotonic.nanoseconds(fromTicks: usage.ri_proc_start_abstime))
  }

  /// This process's own.
  public static func current() -> ProcessCounters? { read(getpid()) }

  private static func openFiles(_ pid: pid_t) -> Int {
    // Without a buffer the answer leaves room for some more, so it's asked again with one.
    let estimate = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
    guard estimate > 0 else { return 0 }
    let entry = MemoryLayout<proc_fdinfo>.stride
    var entries = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(estimate) / entry + 1)
    let bytes = entries.withUnsafeMutableBytes { proc_pidinfo(pid, PROC_PIDLISTFDS, 0, $0.baseAddress, Int32($0.count)) }
    return bytes > 0 ? Int(bytes) / entry : 0
  }
}

/// The difference between two readings.
public struct ProcessUse: Sendable, Hashable {
  public var seconds: Double
  public var cpu: Double
  public var diskRead: UInt64
  public var diskWritten: UInt64
  public var logicalWrites: UInt64
  public var wakeups: UInt64
  public var instructions: UInt64
  public var energy: UInt64

  public init(from start: ProcessCounters, to end: ProcessCounters) {
    seconds = Monotonic.seconds(from: start.time, to: end.time)
    cpu = max(end.cpu - start.cpu, 0)
    diskRead = end.diskRead &- min(start.diskRead, end.diskRead)
    diskWritten = end.diskWritten &- min(start.diskWritten, end.diskWritten)
    logicalWrites = end.logicalWrites &- min(start.logicalWrites, end.logicalWrites)
    wakeups = end.wakeups &- min(start.wakeups, end.wakeups)
    instructions = end.instructions &- min(start.instructions, end.instructions)
    energy = end.energy &- min(start.energy, end.energy)
  }

  /// Processor time as a share of one core, in percent.
  public var cpuPercent: Double { seconds > 0 ? cpu / seconds * 100 : 0 }
}

/// Reads a process's counters at a steady pace on a thread of its own, until it's stopped or the process is gone.
public final class ProcessSampler: Sendable {
  public let pid: pid_t
  private let interval: Double
  private let state = Mutex<(samples: [ProcessCounters], running: Bool)>(([], false))
  private let finished = DispatchSemaphoreBox()
  /// Enough for an hour at five a second, which is longer than anything that's measured.
  static let limit = 18_000

  public init(pid: pid_t, interval: Double = 0.2) {
    self.pid = pid
    self.interval = max(interval, 0.01)
  }

  public func start() {
    let isNew = state.withLock { state -> Bool in
      guard !state.running else { return false }
      state.running = true
      return true
    }
    guard isNew else { return }
    let thread = Thread { [self] in
      while state.withLock({ $0.running }) {
        guard let sample = ProcessCounters.read(pid) else { break }
        state.withLock { state in
          if state.samples.count < Self.limit { state.samples.append(sample) }
        }
        Monotonic.sleep(seconds: interval)
      }
      state.withLock { $0.running = false }
      finished.signal()
    }
    thread.name = "Swirl.sampler"
    thread.qualityOfService = .utility
    thread.start()
  }

  /// What was read so far, oldest first.
  public var samples: [ProcessCounters] { state.withLock { $0.samples } }

  /// Stops reading and returns everything that was read.
  @discardableResult
  public func stop() -> [ProcessCounters] {
    let wasRunning = state.withLock { state -> Bool in
      defer { state.running = false }
      return state.running
    }
    if wasRunning { finished.wait(timeout: interval * 4 + 1) }
    return samples
  }
}

/// A semaphore that a thread signals once when it ends.
final class DispatchSemaphoreBox: Sendable {
  private let semaphore = DispatchSemaphore(value: 0)
  func signal() { semaphore.signal() }
  func wait(timeout seconds: Double) { _ = semaphore.wait(timeout: .now() + seconds) }
}
