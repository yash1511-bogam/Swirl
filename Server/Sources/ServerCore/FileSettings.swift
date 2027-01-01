import Foundation

/// Which settings of the file to apply. A value in the file applies when it's new or changed since it was last applied, so
/// that what someone changes in an app stays until the owner changes that setting in the file (Docs/SERVER.md).
public enum FileSettings {
  /// The name of the record in each person's data folder.
  public static let recordName = "Server Settings.json"

  /// The same value always gives the same text. Values are JSON's, as the engine takes them.
  public static func canonical(_ value: Any) -> String {
    let data = (try? JSONSerialization.data(withJSONObject: ["v": value], options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data()
    return String(decoding: data, as: UTF8.self)
  }

  public static func record(_ settings: [String: Any]) -> [String: String] { settings.mapValues(canonical) }

  /// The names whose value in the file isn't what was applied from it before.
  public static func changed(_ settings: [String: Any], since applied: [String: String]) -> [String] {
    settings.keys.sorted().filter { applied[$0] != settings[$0].map(canonical) }
  }

  public static func load(_ url: URL) -> [String: String] {
    guard let data = try? Data(contentsOf: url), data.count < 4 << 20 else { return [:] }
    return (try? JSONDecoder().decode([String: String].self, from: data)) ?? [:]
  }

  public static func save(_ record: [String: String], to url: URL) throws {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
    try encoder.encode(record).write(to: url, options: .atomic)
  }
}
