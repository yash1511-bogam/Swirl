#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Android)
import Android
#endif
import Foundation
import Synchronization

/// Keeps the input that's running, so that whatever ends the program leaves it behind as a file: a crash, a sanitizer's
/// report, a hang, or too much memory. Those files become regression tests (see Fuzz/Regressions).
///
/// The signal handler may only do what's safe in one: no memory is allocated there, everything it needs is prepared.
enum CrashGuard {
  nonisolated(unsafe) private static var input: UnsafeMutablePointer<UInt8>?
  nonisolated(unsafe) private static var capacity = 0
  nonisolated(unsafe) private static var length = 0
  /// The start of every file's name, and room for the rest.
  nonisolated(unsafe) private static var path: UnsafeMutablePointer<CChar>?
  nonisolated(unsafe) private static var prefixLength = 0
  private static let pathCapacity = 4096
  private static let isSaved = Atomic(false)
  /// When the running input started, in nanoseconds since boot, or 0 between inputs.
  private static let started = Atomic<UInt64>(0)
  private static let timeout = Atomic<UInt64>(0)
  private static let memoryLimit = Atomic<UInt64>(0)

  /// Sets everything up. `prefix` is libFuzzer's `-artifact_prefix`: a folder ending in "/" or the start of a name.
  static func install(capacity: Int, prefix: String, timeoutSeconds: Int, memoryLimitMB: Int) {
    self.capacity = max(capacity, 1)
    input = .allocate(capacity: self.capacity)
    let bytes = Array(prefix.utf8.prefix(pathCapacity - 64))
    path = .allocate(capacity: pathCapacity)
    for (index, byte) in bytes.enumerated() { path![index] = CChar(bitPattern: byte) }
    prefixLength = bytes.count
    timeout.store(UInt64(max(timeoutSeconds, 1)) * 1_000_000_000, ordering: .relaxed)
    memoryLimit.store(UInt64(max(memoryLimitMB, 0)) << 20, ordering: .relaxed)
    // Everything the handler touches exists before it can run.
    _ = isSaved.load(ordering: .relaxed)
    length = 0
    // On a stack of their own: after a stack overflow, the thread's own has no room left for the handler.
    #if canImport(Darwin)
    var alternate = stack_t(ss_sp: .allocate(byteCount: 1 << 18, alignment: 16), ss_size: 1 << 18, ss_flags: 0)
    _ = sigaltstack(&alternate, nil)
    var action = sigaction()
    action.__sigaction_u.__sa_handler = onSignal
    action.sa_flags = SA_ONSTACK
    for number in [SIGSEGV, SIGBUS, SIGILL, SIGTRAP, SIGABRT, SIGFPE] { _ = sigaction(number, &action, nil) }
    #else
    for number in [SIGSEGV, SIGBUS, SIGILL, SIGTRAP, SIGABRT, SIGFPE] { _ = signal(number, onSignal) }
    #endif
    installDeathCallback()
    let watchdog = Thread { watch() }
    watchdog.name = "swirl-fuzz watchdog"
    watchdog.start()
  }

  /// Notes the input that's about to run.
  static func arm(_ bytes: [UInt8]) {
    guard let input else { return }
    length = min(bytes.count, capacity)
    bytes.withUnsafeBufferPointer { if let base = $0.baseAddress { input.update(from: base, count: length) } }
    started.store(now(), ordering: .relaxed)
  }

  static func disarm() { started.store(0, ordering: .relaxed) }

  /// An entrance broke its promise for this input: it's kept like a crash.
  static func fail(_ target: String, _ message: String) -> Never {
    FileHandle.standardError.write(Data("\n==swirl-fuzz== \(target): \(message)\n".utf8))
    save("crash")
    exit(1)
  }

  private static func now() -> UInt64 { DispatchTime.now().uptimeNanoseconds }

  private static func watch() {
    while true {
      usleep(200_000)
      let start = started.load(ordering: .relaxed)
      if start != 0, now() &- start > timeout.load(ordering: .relaxed) {
        say("an input took longer than \(timeout.load(ordering: .relaxed) / 1_000_000_000) s")
        save("timeout")
        _exit(70)
      }
      let limit = memoryLimit.load(ordering: .relaxed)
      if limit > 0, peakMemory() > limit {
        say("more than \(limit >> 20) MB of memory")
        save("oom")
        _exit(71)
      }
    }
  }

  private static func say(_ text: String) { FileHandle.standardError.write(Data("\n==swirl-fuzz== \(text)\n".utf8)) }

  /// The most memory the program has held at once, in bytes.
  private static func peakMemory() -> UInt64 {
    var usage = rusage()
    #if canImport(Darwin)
    guard getrusage(RUSAGE_SELF, &usage) == 0 else { return 0 }
    return UInt64(max(usage.ru_maxrss, 0))
    #elseif canImport(Glibc)
    // Glibc's RUSAGE_SELF is a case of an enumeration, which its getrusage takes as a number or as that enumeration.
    guard getrusage(__rusage_who_t(RUSAGE_SELF.rawValue), &usage) == 0 else { return 0 }
    return UInt64(max(usage.ru_maxrss, 0)) * 1024
    #else
    guard getrusage(RUSAGE_SELF, &usage) == 0 else { return 0 }
    return UInt64(max(usage.ru_maxrss, 0)) * 1024
    #endif
  }

  private static func installDeathCallback() {
    #if canImport(Darwin)
    let everywhere = UnsafeMutableRawPointer(bitPattern: -2)
    #else
    let everywhere: UnsafeMutableRawPointer? = nil
    #endif
    // Only there when a sanitizer is linked in. It reports and ends the program without a signal.
    guard let symbol = dlsym(everywhere, "__sanitizer_set_death_callback") else { return }
    typealias Callback = @convention(c) () -> Void
    let setCallback = unsafeBitCast(symbol, to: (@convention(c) (Callback?) -> Void).self)
    setCallback(onDeath)
  }

  /// Writes the running input to `<prefix><kind>-<hash>`. Safe in a signal handler, and does it only once.
  static func save(_ kind: StaticString) {
    guard let input, let path, !isSaved.exchange(true, ordering: .relaxed) else { return }
    var position = prefixLength
    func put(_ byte: UInt8) {
      guard position < pathCapacity - 1 else { return }
      path[position] = CChar(bitPattern: byte)
      position += 1
    }
    kind.withUTF8Buffer { for byte in $0 { put(byte) } }
    put(UInt8(ascii: "-"))
    // FNV-1a: no tables, no memory.
    var hash: UInt64 = 0xCBF2_9CE4_8422_2325
    for index in 0..<length {
      hash ^= UInt64(input[index])
      hash = hash &* 0x0000_0100_0000_01B3
    }
    let digits: StaticString = "0123456789abcdef"
    digits.withUTF8Buffer { digits in
      for shift in stride(from: 60, through: 0, by: -4) { put(digits[Int(hash >> UInt64(shift) & 0xF)]) }
    }
    path[position] = 0
    let file = open(path, O_WRONLY | O_CREAT | O_TRUNC, 0o644)
    if file >= 0 {
      _ = write(file, input, length)
      _ = close(file)
    }
    let note: StaticString = "\n==swirl-fuzz== the input is saved as "
    note.withUTF8Buffer { _ = write(2, $0.baseAddress, $0.count) }
    _ = write(2, path, position)
    let end: StaticString = "\n"
    end.withUTF8Buffer { _ = write(2, $0.baseAddress, $0.count) }
  }
}

private func onSignal(_ number: Int32) {
  CrashGuard.save("crash")
  _ = signal(number, SIG_DFL)
  _ = raise(number)
}

private func onDeath() { CrashGuard.save("crash") }
