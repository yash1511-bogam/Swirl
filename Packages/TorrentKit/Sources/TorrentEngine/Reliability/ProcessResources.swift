#if os(Android)
import Android
#elseif os(Linux)
import Glibc
#else
import Darwin
#endif
#if os(iOS) || os(visionOS)
import os
#endif
import Foundation

/// What this process holds now, as the system itself counts it: its memory, its threads and its open files. The long
/// runs watch that none of it grows, and the diagnostics report shows it. What a system doesn't tell an app is nil.
public struct ProcessResources: Sendable, Hashable, Codable {
  /// Bytes of memory that are resident now. iOS doesn't tell.
  public var resident: UInt64?
  /// What Apple's systems charge the app for: what's resident and compressed, without shared libraries.
  public var footprint: UInt64?
  /// What iOS still lets the app use before it ends it.
  public var available: UInt64?
  public var threads: Int?
  public var openFiles: Int?

  public init(resident: UInt64? = nil, footprint: UInt64? = nil, available: UInt64? = nil, threads: Int? = nil, openFiles: Int? = nil) {
    self.resident = resident
    self.footprint = footprint
    self.available = available
    self.threads = threads
    self.openFiles = openFiles
  }

  /// This process's, now.
  public static func current() -> ProcessResources {
    var resources = ProcessResources()
    #if os(macOS)
    let pid = getpid()
    var usage = rusage_info_v4()
    let status = withUnsafeMutablePointer(to: &usage) { pointer in
      pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V4, $0) }
    }
    if status == 0 {
      resources.resident = usage.ri_resident_size
      resources.footprint = usage.ri_phys_footprint
    }
    var task = proc_taskinfo()
    let size = Int32(MemoryLayout<proc_taskinfo>.size)
    if proc_pidinfo(pid, PROC_PIDTASKINFO, 0, &task, size) == size { resources.threads = Int(task.pti_threadnum) }
    resources.openFiles = openDescriptors(pid)
    #elseif canImport(Darwin)
    let available = os_proc_available_memory()
    if available > 0 { resources.available = UInt64(available) }
    resources.openFiles = probedDescriptors()
    #else
    if let status = try? String(contentsOfFile: "/proc/self/status", encoding: .utf8) {
      for line in status.split(separator: "\n") {
        let parts = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
        guard parts.count >= 2 else { continue }
        if parts[0] == "VmRSS:", let kilobytes = UInt64(parts[1]) { resources.resident = kilobytes * 1024 }
        if parts[0] == "Threads:", let count = Int(parts[1]) { resources.threads = count }
      }
    }
    // Listing the folder opens one more, which isn't the app's.
    if let names = try? FileManager.default.contentsOfDirectory(atPath: "/proc/self/fd") { resources.openFiles = max(names.count - 1, 0) }
    #endif
    return resources
  }

  #if os(macOS)
  private static func openDescriptors(_ pid: pid_t) -> Int? {
    // Without a buffer the answer leaves room for some more, so it's asked again with one.
    let estimate = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
    guard estimate > 0 else { return nil }
    let entry = MemoryLayout<proc_fdinfo>.stride
    var entries = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(estimate) / entry + 16)
    let bytes = entries.withUnsafeMutableBytes { proc_pidinfo(pid, PROC_PIDLISTFDS, 0, $0.baseAddress, Int32($0.count)) }
    return bytes > 0 ? Int(bytes) / entry : nil
  }
  #elseif canImport(Darwin)
  /// iOS doesn't list them, so every number up to the highest the app may have is asked whether it's open.
  private static func probedDescriptors() -> Int? {
    let highest = min(Int(getdtablesize()), 1 << 16)
    guard highest > 0 else { return nil }
    var count = 0
    for descriptor in 0..<Int32(highest) where fcntl(descriptor, F_GETFD) != -1 { count += 1 }
    return count
  }
  #endif

  /// As plain lines for the diagnostics report.
  public var lines: [String] {
    func size(_ bytes: UInt64) -> String { String(format: "%.1f MB", Double(bytes) / 1_048_576) }
    var parts: [String] = []
    if let resident { parts.append("resident \(size(resident))") }
    if let footprint { parts.append("footprint \(size(footprint))") }
    if let available { parts.append("still available \(size(available))") }
    if let threads { parts.append("threads \(threads)") }
    if let openFiles { parts.append("open files \(openFiles)") }
    return parts.isEmpty ? [] : ["Process: " + parts.joined(separator: ", ")]
  }
}
