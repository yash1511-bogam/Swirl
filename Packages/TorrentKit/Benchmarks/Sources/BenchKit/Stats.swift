/// The few statistics a measurement needs. Medians everywhere: one run that the system disturbed mustn't move a result.
public enum Stats {
  public static func median(_ values: [Double]) -> Double { percentile(values, 50) }

  /// Linear between the two nearest values, like most tools do. 0 for no values.
  public static func percentile(_ values: [Double], _ percent: Double) -> Double {
    let sorted = values.filter(\.isFinite).sorted()
    guard let first = sorted.first else { return 0 }
    guard sorted.count > 1 else { return first }
    let position = min(max(percent, 0), 100) / 100 * Double(sorted.count - 1)
    let lower = Int(position)
    let upper = min(lower + 1, sorted.count - 1)
    return sorted[lower] + (sorted[upper] - sorted[lower]) * (position - Double(lower))
  }

  public static func mean(_ values: [Double]) -> Double {
    let finite = values.filter(\.isFinite)
    return finite.isEmpty ? 0 : finite.reduce(0, +) / Double(finite.count)
  }

  /// The median distance from the median, which one wild value doesn't change.
  public static func medianAbsoluteDeviation(_ values: [Double]) -> Double {
    let middle = median(values)
    return median(values.map { abs($0 - middle) })
  }
}
