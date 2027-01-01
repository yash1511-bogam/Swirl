import Darwin
import Foundation

/// The Mac that measured. Numbers from different machines aren't compared, so this is part of every results file.
public struct MachineInfo: Codable, Sendable, Hashable {
  /// The name the baseline is stored under: `SWIRL_BENCH_MACHINE`, or the model.
  public var label: String
  /// Such as "Mac16,10".
  public var model: String
  /// Such as "Apple M4".
  public var chip: String
  public var performanceCores: Int
  public var efficiencyCores: Int
  public var memory: UInt64
  /// Such as "26.2 (25C56)".
  public var system: String
  /// Things that make one run slower than another on the same Mac.
  public var thermalState: String
  public var lowPowerMode: Bool
  public var onBattery: Bool?

  public init(label: String, model: String, chip: String, performanceCores: Int, efficiencyCores: Int, memory: UInt64, system: String,
    thermalState: String, lowPowerMode: Bool, onBattery: Bool?)
  {
    self.label = label
    self.model = model
    self.chip = chip
    self.performanceCores = performanceCores
    self.efficiencyCores = efficiencyCores
    self.memory = memory
    self.system = system
    self.thermalState = thermalState
    self.lowPowerMode = lowPowerMode
    self.onBattery = onBattery
  }

  public static func current(label: String? = nil) -> MachineInfo {
    let model = text("hw.model") ?? "Unknown"
    let environment = ProcessInfo.processInfo.environment["SWIRL_BENCH_MACHINE"].flatMap { $0.isEmpty ? nil : $0 }
    let thermal: String =
      switch ProcessInfo.processInfo.thermalState {
      case .nominal: "nominal"
      case .fair: "fair"
      case .serious: "serious"
      case .critical: "critical"
      @unknown default: "unknown"
      }
    let performance = number("hw.perflevel0.physicalcpu") ?? number("hw.physicalcpu") ?? 0
    return MachineInfo(
      label: Self.safeLabel(label ?? environment ?? model), model: model, chip: text("machdep.cpu.brand_string") ?? "Unknown",
      performanceCores: performance, efficiencyCores: number("hw.perflevel1.physicalcpu") ?? 0, memory: UInt64(number64("hw.memsize") ?? 0),
      system: "\(text("kern.osproductversion") ?? "?") (\(text("kern.osversion") ?? "?"))", thermalState: thermal,
      lowPowerMode: ProcessInfo.processInfo.isLowPowerModeEnabled, onBattery: batteryPower())
  }

  /// Whether two results came from the same kind of machine, so that their numbers can be compared at all.
  public func isComparable(with other: MachineInfo) -> Bool {
    model == other.model && chip == other.chip && memory == other.memory && performanceCores == other.performanceCores
      && efficiencyCores == other.efficiencyCores
  }

  /// Usable as a file name.
  public static func safeLabel(_ label: String) -> String {
    let allowed = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_.,")
    let cleaned = String(label.map { allowed.contains($0) ? $0 : "-" }.prefix(80))
    return cleaned.isEmpty || cleaned.allSatisfy({ $0 == "." }) ? "machine" : cleaned
  }

  private static func text(_ name: String) -> String? {
    var size = 0
    guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0, size < 4_096 else { return nil }
    var buffer = [CChar](repeating: 0, count: size)
    guard sysctlbyname(name, &buffer, &size, nil, 0) == 0 else { return nil }
    return String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
  }

  private static func number(_ name: String) -> Int? {
    var value: Int32 = 0
    var size = MemoryLayout<Int32>.size
    guard sysctlbyname(name, &value, &size, nil, 0) == 0 else { return nil }
    return Int(value)
  }

  private static func number64(_ name: String) -> Int64? {
    var value: Int64 = 0
    var size = MemoryLayout<Int64>.size
    guard sysctlbyname(name, &value, &size, nil, 0) == 0 else { return nil }
    return value
  }

  /// Laptops measure differently on battery. `pmset` says, and nothing is lost if it can't be asked.
  private static func batteryPower() -> Bool? {
    guard let output = try? ChildProcess.output(of: "/usr/bin/pmset", ["-g", "batt"], timeout: 5) else { return nil }
    if output.contains("'Battery Power'") { return true }
    if output.contains("'AC Power'") { return false }
    return nil
  }
}
