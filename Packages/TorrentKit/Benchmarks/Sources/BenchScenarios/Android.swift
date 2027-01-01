import BenchKit
import Foundation

/// The Android app on a phone or an emulator, measured from this Mac through `adb`, the way Macrobenchmark measures: cold
/// starts, frames while the list scrolls, memory, the processor while it sits still, and on a phone the battery.
///
/// Frames and the battery only mean something on a real device. An emulator has neither a real GPU nor a battery, so its
/// numbers are only good for seeing that the measurement works.
public struct AndroidOptions: Sendable {
  public var adb: URL
  public var serial: String?
  public var package = "app.bitrig.swirl"
  public var activity = ".MainActivity"
  public var launches = 5
  public var swipes = 20
  public var idleSeconds = 60.0
  /// A library to install first, such as the 5,000 transfers of `swirl-bench library`. Only a debuggable app lets
  /// `run-as` put it in place.
  public var library: URL?
  /// Also how long a blocklist of a million ranges takes to load, with the app's own test on the device
  /// (`BlocklistLoadTest`), which has to be installed: `./gradlew :app:installDebug :app:installDebugAndroidTest`.
  public var blocklist = false

  public init(adb: URL) { self.adb = adb }
}

public enum AndroidMeasurement {
  public struct Problem: Error, CustomStringConvertible {
    public var description: String
  }

  public static func run(_ options: AndroidOptions, say: @Sendable (String) -> Void) async -> (machine: MachineInfo, runs: [BenchRun]) {
    var runs: [BenchRun] = []
    var notes: [String] = []
    var machine = MachineInfo(
      label: "android", model: "unknown", chip: "unknown", performanceCores: 0, efficiencyCores: 0, memory: 0, system: "Android", thermalState: "unknown",
      lowPowerMode: false, onBattery: nil)
    func adb(_ arguments: [String], timeout: Double = 120) throws -> String {
      try ChildProcess.output(of: options.adb.path, (options.serial.map { ["-s", $0] } ?? []) + arguments, timeout: timeout)
    }
    func shell(_ command: String, timeout: Double = 120) throws -> String { try adb(["shell", command], timeout: timeout) }
    func property(_ name: String) throws -> String { try shell("getprop \(name)").trimmingCharacters(in: .whitespacesAndNewlines) }
    let component = "\(options.package)/\(options.activity)"
    do {
      let model = try property("ro.product.model")
      let release = try property("ro.build.version.release")
      let soc = try property("ro.soc.model")
      let hardware = try property("ro.hardware")
      let isEmulator = try property("ro.kernel.qemu") == "1"
      machine.model = model.isEmpty ? "unknown" : model
      machine.label = MachineInfo.safeLabel("android-\(machine.model)")
      machine.chip = soc.isEmpty ? hardware : soc
      machine.system = "Android \(release)"
      machine.performanceCores = Int(try shell("nproc").trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
      machine.memory = UInt64(parseMemoryTotal(try shell("cat /proc/meminfo")) ?? 0)
      machine.lowPowerMode = try shell("settings get global low_power").trimmingCharacters(in: .whitespacesAndNewlines) == "1"
      notes.append("\(model), Android \(release)\(isEmulator ? ", an emulator: frames and the battery don't mean anything there" : "")")
      let debuggable = try shell("run-as \(options.package) id").contains("uid=")
      notes.append(debuggable ? "A debuggable build: Compose is much slower than in a release build." : "A release build.")

      if let library = options.library {
        guard debuggable else { throw Problem(description: "Only a debuggable build lets run-as install a library") }
        say("Installing the library")
        _ = try adb(["push", library.path, "/data/local/tmp/swirl-library.sqlite"], timeout: 600)
        _ = try shell("am force-stop \(options.package)")
        _ = try shell(
          "run-as \(options.package) sh -c 'mkdir -p files/engine && rm -f files/engine/Library.sqlite-wal files/engine/Library.sqlite-shm "
            + "&& cp /data/local/tmp/swirl-library.sqlite files/engine/Library.sqlite'")
        _ = try shell("rm -f /data/local/tmp/swirl-library.sqlite")
      }

      say("Cold starts")
      var launch = BenchRun(scenario: "android.cold-start", client: "swirl", notes: notes)
      var totals: [Double] = [], drawn: [Double] = []
      for _ in 0..<max(options.launches, 1) {
        _ = try shell("am force-stop \(options.package)")
        Monotonic.sleep(seconds: 2)
        _ = try shell("logcat -c")
        let output = try shell("am start -W -S -n \(component) -a android.intent.action.MAIN -c android.intent.category.LAUNCHER")
        guard let total = parseLaunch(output) else { throw Problem(description: "am start said: \(output.prefix(300))") }
        totals.append(total)
        Monotonic.sleep(seconds: 4)
        // The app reports once its list shows the transfers (`reportFullyDrawn`), and the system notes when that was.
        if let full = parseFullyDrawn(try shell("logcat -d -s ActivityTaskManager:I ActivityManager:I"), package: options.package) { drawn.append(full) }
      }
      launch.metrics.append(.time("timeToFirstFrame", seconds: Stats.median(totals)))
      if drawn.isEmpty {
        launch.notes.append("The app didn't report within 4 seconds that its list was drawn.")
      } else {
        launch.metrics.append(.time("timeToFullDisplay", seconds: Stats.median(drawn)))
      }
      runs.append(launch)

      say("Scrolling the list")
      Monotonic.sleep(seconds: 8)
      let size = parseScreenSize(try shell("wm size")) ?? (1_080, 2_400)
      _ = try shell("dumpsys gfxinfo \(options.package) reset")
      for index in 0..<max(options.swipes, 1) {
        let (from, to) = index % 2 == 0 ? (0.75, 0.25) : (0.25, 0.75)
        _ = try shell("input swipe \(size.0 / 2) \(Int(Double(size.1) * from)) \(size.0 / 2) \(Int(Double(size.1) * to)) 250")
        Monotonic.sleep(seconds: 0.6)
      }
      var frames = BenchRun(scenario: "android.scrolling", client: "swirl", notes: notes)
      let stats = parseFrames(try shell("dumpsys gfxinfo \(options.package)"))
      if let value = stats.jankyPercent { frames.metrics.append(.other("jankyFrames", value, unit: "%")) }
      for (name, value) in [("frame50", stats.p50), ("frame90", stats.p90), ("frame95", stats.p95), ("frame99", stats.p99)] {
        if let value { frames.metrics.append(.time(name, seconds: value / 1_000)) }
      }
      if let total = stats.total { frames.metrics.append(.other("framesRendered", Double(total), unit: "frames", better: .higher)) }
      if frames.metrics.isEmpty { frames.failure = "gfxinfo had no frame statistics" }
      runs.append(frames)

      say("Sitting still for \(Int(options.idleSeconds)) seconds")
      var idle = BenchRun(scenario: "android.idle", client: "swirl", notes: notes)
      let pid = try shell("pidof \(options.package)").trimmingCharacters(in: .whitespacesAndNewlines).split(separator: " ").first.map(String.init) ?? ""
      guard !pid.isEmpty else { throw Problem(description: "The app isn't running") }
      let ticks = Double(try shell("getconf CLK_TCK").trimmingCharacters(in: .whitespacesAndNewlines)) ?? 100
      if !isEmulator { _ = try shell("dumpsys batterystats --reset") }
      let before = parseProcessTicks(try shell("cat /proc/\(pid)/stat"))
      let start = Monotonic.now
      Monotonic.sleep(seconds: options.idleSeconds)
      let after = parseProcessTicks(try shell("cat /proc/\(pid)/stat"))
      let seconds = Monotonic.seconds(from: start, to: Monotonic.now)
      if let before, let after, seconds > 0 {
        idle.metrics.append(BenchMetric("cpuPercent", (after - before) / ticks / seconds * 100, unit: "%", kind: .time, better: .lower))
      }
      if let pss = parseMemory(try shell("dumpsys meminfo \(options.package)")) { idle.metrics.append(.memory("memoryLasting", bytes: pss)) }
      if !isEmulator {
        let uid = parseUserID(try shell("dumpsys package \(options.package)"))
        if let uid, let drain = parsePower(try shell("dumpsys batterystats --charged \(options.package)", timeout: 300), uid: uid) {
          idle.metrics.append(.other("batteryDrain", drain, unit: "mAh"))
        } else {
          idle.notes.append("batterystats had no estimate for the app.")
        }
      }
      runs.append(idle)

      if options.blocklist {
        say("Loading a blocklist of a million ranges")
        var load = BenchRun(scenario: "android.blocklist", client: "swirl", notes: notes)
        load.targets = [BenchTarget("loadTime", .atMost, 2, unit: "s", source: "a million entries load within two seconds on a phone")]
        let output = try shell(
          "am instrument -w -r -e swirl.only BlocklistLoadTest \(options.package).test/\(options.package).SandboxTestRunner", timeout: 900)
        if let seconds = parseStatus(output, key: "swirl.blocklist.loadSeconds") {
          load.metrics.append(.time("loadTime", seconds: seconds))
        } else {
          load.failure = "The test on the device measured nothing: \(output.suffix(400))"
        }
        runs.append(load)
      }
    } catch {
      runs.append(BenchRun(scenario: "android", client: "swirl", notes: notes, failure: String(describing: error)))
    }
    return (machine, runs)
  }

  // MARK: Reading what Android says

  /// A number a test on the device reported, from `am instrument -r`: "INSTRUMENTATION_STATUS: name=1.234".
  public static func parseStatus(_ output: String, key: String) -> Double? {
    let prefix = "INSTRUMENTATION_STATUS: \(key)="
    for line in output.split(whereSeparator: \.isNewline) {
      let text = line.trimmingCharacters(in: .whitespaces)
      guard text.hasPrefix(prefix), let value = Double(text.dropFirst(prefix.count)), value.isFinite, value >= 0, value < 86_400 else { continue }
      return value
    }
    return nil
  }

  /// "MemTotal:  7812345 kB" from `/proc/meminfo`, in bytes.
  public static func parseMemoryTotal(_ output: String) -> Double? {
    for line in output.split(whereSeparator: \.isNewline) where line.hasPrefix("MemTotal:") {
      if let kilobytes = line.split(separator: " ").compactMap({ Double($0) }).first, kilobytes > 0, kilobytes < 1e12 { return kilobytes * 1_024 }
    }
    return nil
  }

  /// Milliseconds to the first frame from `am start -W`, in seconds.
  public static func parseLaunch(_ output: String) -> Double? {
    for line in output.split(whereSeparator: \.isNewline) {
      let text = line.trimmingCharacters(in: .whitespaces)
      if text.hasPrefix("TotalTime:"), let value = Double(text.dropFirst("TotalTime:".count).trimmingCharacters(in: .whitespaces)), value >= 0,
        value < 600_000
      {
        return value / 1_000
      }
    }
    return nil
  }

  /// When the app said its screen was fully drawn, from the log: "Fully drawn app.bitrig.swirl/.MainActivity: +1s234ms", in
  /// seconds. Android writes the time as minutes, seconds and milliseconds, leaving out what's zero.
  public static func parseFullyDrawn(_ output: String, package: String) -> Double? {
    for line in output.split(whereSeparator: \.isNewline) {
      guard let start = line.range(of: "Fully drawn \(package)/"), let plus = line[start.upperBound...].range(of: ": +") else { continue }
      var total = 0.0, digits = "", isRead = false
      var rest = line[plus.upperBound...]
      while let first = rest.first {
        if first.isASCII, first.isNumber {
          guard digits.count < 9 else { return nil }
          digits.append(first)
          rest = rest.dropFirst()
          continue
        }
        guard let value = Double(digits) else { break }
        if rest.hasPrefix("ms") {
          total += value / 1_000
          rest = rest.dropFirst(2)
        } else if first == "s" {
          total += value
          rest = rest.dropFirst()
        } else if first == "m" {
          total += value * 60
          rest = rest.dropFirst()
        } else {
          return nil
        }
        digits = ""
        isRead = true
      }
      return isRead && digits.isEmpty && total < 600 ? total : nil
    }
    return nil
  }

  /// "Physical size: 1080x2400", or the override if there's one.
  public static func parseScreenSize(_ output: String) -> (Int, Int)? {
    var size: (Int, Int)?
    for line in output.split(whereSeparator: \.isNewline) {
      guard let colon = line.lastIndex(of: ":") else { continue }
      let parts = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces).split(separator: "x")
      guard parts.count == 2, let width = Int(parts[0]), let height = Int(parts[1]), (100...20_000).contains(width), (100...20_000).contains(height) else {
        continue
      }
      size = (width, height)
    }
    return size
  }

  public struct FrameStats: Sendable, Equatable {
    public var total: Int?
    public var jankyPercent: Double?
    /// Milliseconds.
    public var p50: Double?
    public var p90: Double?
    public var p95: Double?
    public var p99: Double?
  }

  /// The summary of `dumpsys gfxinfo <package>`.
  public static func parseFrames(_ output: String) -> FrameStats {
    var stats = FrameStats()
    func number(_ text: Substring) -> Double? {
      let digits = text.drop { !$0.isNumber }.prefix { $0.isNumber || $0 == "." }
      return Double(digits)
    }
    for line in output.split(whereSeparator: \.isNewline) {
      let text = line.trimmingCharacters(in: .whitespaces)[...]
      if text.hasPrefix("Total frames rendered:") {
        stats.total = number(text.dropFirst("Total frames rendered:".count)).map { Int($0) }
      } else if text.hasPrefix("Janky frames:"), stats.jankyPercent == nil, let open = text.firstIndex(of: "(") {
        stats.jankyPercent = number(text[open...])
      } else if text.hasPrefix("50th percentile:") {
        stats.p50 = number(text.dropFirst("50th percentile:".count))
      } else if text.hasPrefix("90th percentile:") {
        stats.p90 = number(text.dropFirst("90th percentile:".count))
      } else if text.hasPrefix("95th percentile:") {
        stats.p95 = number(text.dropFirst("95th percentile:".count))
      } else if text.hasPrefix("99th percentile:") {
        stats.p99 = number(text.dropFirst("99th percentile:".count))
      }
    }
    return stats
  }

  /// The process's processor time from `/proc/<pid>/stat`, in clock ticks: user and system time, fields 14 and 15. The name
  /// in parentheses may itself have spaces and parentheses, so fields are counted from its end.
  public static func parseProcessTicks(_ stat: String) -> Double? {
    guard let close = stat.lastIndex(of: ")") else { return nil }
    let fields = stat[stat.index(after: close)...].split(separator: " ")
    // After the name come the state (field 3) and then field 4 onwards, so field 14 is the twelfth here.
    guard fields.count > 12, let user = Double(fields[11]), let system = Double(fields[12]), user >= 0, system >= 0 else { return nil }
    return user + system
  }

  /// The app's proportional memory in bytes, from `dumpsys meminfo <package>`.
  public static func parseMemory(_ output: String) -> Double? {
    for line in output.split(whereSeparator: \.isNewline) {
      let text = line.trimmingCharacters(in: .whitespaces)
      if text.hasPrefix("TOTAL PSS:") || text.hasPrefix("TOTAL:") || text.hasPrefix("TOTAL ") {
        let numbers = text.split(separator: " ").compactMap { Double($0) }
        if let kilobytes = numbers.first, kilobytes > 0, kilobytes < 1e9 { return kilobytes * 1_024 }
      }
    }
    return nil
  }

  /// "userId=10123" from `dumpsys package`.
  public static func parseUserID(_ output: String) -> Int? {
    guard let range = output.range(of: "userId=") else { return nil }
    return Int(output[range.upperBound...].prefix { $0.isNumber })
  }

  /// The app's share of the battery in mAh, from the estimate of `dumpsys batterystats --charged`, where it's listed as
  /// "UID u0a123: 1.23 ( … )".
  public static func parsePower(_ output: String, uid: Int) -> Double? {
    guard uid >= 10_000 else { return nil }
    let name = "UID u0a\(uid - 10_000):"
    for line in output.split(whereSeparator: \.isNewline) {
      let text = line.trimmingCharacters(in: .whitespaces)
      guard text.hasPrefix(name) else { continue }
      let rest = text.dropFirst(name.count).trimmingCharacters(in: .whitespaces)
      if let value = Double(rest.prefix { $0.isNumber || $0 == "." }), value >= 0, value < 1e6 { return value }
    }
    return nil
  }
}
