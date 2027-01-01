import SwiftUI
import TorrentEngine

/// Slow transfers and the order of seeds, on the Queue page. Both are the engine's (`QueueRules`), the same on every device.
struct QueueRulesSections: View {
  @Environment(AppSettings.self) private var settings

  private static let speeds = [1, 2, 5, 10, 20, 50, 100, 250].map { $0 * 1_024 }
  private static let patiences = [30, 60, 2 * 60, 5 * 60, 10 * 60, 30 * 60, 3_600]

  var body: some View {
    let slow = settings.queue.slow
    Section {
      Toggle("Let slow transfers make room", isOn: rule(\.slow.isEnabled).animation(Motion.considerate(Motion.regular)))
      if slow.isEnabled {
        Picker("Downloads slower than", selection: rule(\.slow.downloadThreshold).felt) {
          ForEach(Self.including(slow.downloadThreshold, in: Self.speeds), id: \.self) { Text(Format.rate(Double($0))).tag($0) }
        }
        Picker("Seeds slower than", selection: rule(\.slow.uploadThreshold).felt) {
          ForEach(Self.including(slow.uploadThreshold, in: Self.speeds), id: \.self) { Text(Format.rate(Double($0))).tag($0) }
        }
        Picker("For at least", selection: rule(\.slow.patience).felt) {
          ForEach(Self.including(slow.patience, in: Self.patiences), id: \.self) { Text(Self.duration($0)).tag($0) }
        }
      }
    } header: {
      Text("Slow Transfers")
    } footer: {
      Text(
        slow.isEnabled
          ? "A transfer that hardly moves for this long no longer takes a place in the queue, so the next one can start. It takes its place again as soon as it’s faster."
          : "Off unless you turn it on: more transfers at once make this device known to more swarms.")
    }
    Section {
      Picker("Seeding order", selection: rule(\.seedingOrder).felt) {
        Text("Queue Order").tag(SeedingOrder.queue)
        Text("Those That Need It Most").tag(SeedingOrder.need)
      }
    } footer: {
      Text(
        settings.queue.seedingOrder == .need
          ? "First the seeds that haven’t reached their seeding goal, the furthest from it first, then those with the fewest other seeds, then those that went longest without uploading. A seed that started keeps its place for a while."
          : "Within each priority, finished transfers seed in the order of the queue.")
    }
  }

  private func rule<Value>(_ path: WritableKeyPath<QueueRules, Value>) -> Binding<Value> {
    Binding { settings.queue[keyPath: path] } set: { settings.queue[keyPath: path] = $0 }
  }

  /// The usual choices, and the one that's set if it's another, such as from a backup or another device.
  static func including<Value: Comparable>(_ current: Value, in usual: [Value]) -> [Value] {
    usual.contains(current) ? usual : (usual + [current]).sorted()
  }

  /// "30 seconds", "2 minutes", "1 hour".
  static func duration(_ seconds: Int) -> String {
    Duration.seconds(seconds).formatted(.units(allowed: [.hours, .minutes, .seconds], width: .wide, maximumUnitCount: 2))
  }
}
