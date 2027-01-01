import Foundation
import TorrentEngine

/// What Swirl Server needs of the engine besides Android's calls (Docs/SERVER.md): its settings file is checked before
/// anything changes and applied before the engine first connects, and several people's engines share the server's memory.
extension EngineHost {
  /// What kind of value a setting takes.
  public enum SettingKind: String, Sendable {
    case flag, whole, decimal, text, list, table
  }

  /// Every setting by its name in `settings.get` and `settings.set`, with the kind of value it takes, or nil where settings can't
  /// be made to look at.
  @MainActor
  public static func settingKinds() -> [String: SettingKind]? {
    guard let scratch = Scratch() else { return nil }
    defer { scratch.remove() }
    var kinds: [String: SettingKind] = [:]
    for (name, value) in SettingsTable.all(scratch.settings) { kinds[name] = kind(of: value) }
    // Only there while one is chosen.
    kinds["downloadCloud"] = .table
    return kinds
  }

  /// Checks settings as `settings.set` takes them, on settings of their own, so that nothing changes: what's wrong, by name.
  /// Values of the wrong kind are for the caller to find with `settingKinds()`, since `settings.set` passes over them.
  @MainActor
  public static func checkSettings(_ values: Data) -> [String: String] {
    guard let object = (try? JSONSerialization.jsonObject(with: values)) as? [String: Any] else { return ["": "not a JSON object"] }
    guard let scratch = Scratch() else { return [:] }
    defer { scratch.remove() }
    var problems: [String: String] = [:]
    for (name, value) in object {
      do { try SettingsTable.set([name: value], in: scratch.settings) } catch { problems[name] = describe(error) }
    }
    return problems
  }

  /// Applies settings before the engine starts, so that nothing connects with older ones; once it runs, `settings.set` does.
  /// `HOME` has to be the engine's data folder already, as `start` makes it.
  @MainActor
  public static func applyBeforeStart(_ values: Data, downloadFolder: String) throws {
    guard Engine.current == nil else { return }
    guard let object = try JSONSerialization.jsonObject(with: values) as? [String: Any] else { throw BridgeError.missing("settings") }
    guard !object.isEmpty else { return }
    // The usual folder of a new download, as the engine will have it.
    FolderAccess.defaultDownloadsFolder = URL(filePath: downloadFolder, directoryHint: .isDirectory)
    try SettingsTable.set(object, in: AppSettings())
    _ = UserDefaults.standard.synchronize()
  }

  /// The most memory transfers may use, in bytes, set before the engine starts. Without one, what the kind of device can spare.
  @MainActor
  public static func limitMemory(to bytes: Int?) { AppSettings.memoryLimit = bytes }

  /// What people see in the apps when their space on a server is full, in the language the engine was started with.
  public enum SpaceWords {
    public static var fullTitle: String { String(localized: "Your space on this server is full") }
    public static var refused: String { String(localized: "Your space on this server is full. Make room, or ask the server’s owner for more.") }
    public static func paused(at used: String, of limit: String) -> String {
      String(localized: "Swirl paused your downloads at \(used) of \(limit). They go on when there’s room again.")
    }
    public static func doesNotFit(left: String) -> String { String(localized: "This doesn’t fit into your space on this server: \(left) are left.") }
  }

  private static func kind(of value: Any) -> SettingKind {
    switch value {
    case is Bool: .flag
    case is Int: .whole
    case is Double: .decimal
    case is String: .text
    case is [Any]: .list
    default: .table
    }
  }

  private static func describe(_ error: any Error) -> String {
    func path(_ context: DecodingError.Context) -> String {
      let keys = context.codingPath.map(\.stringValue).filter { !$0.isEmpty }
      return keys.isEmpty ? "" : " (\(keys.joined(separator: ".")))"
    }
    switch error {
    case DecodingError.keyNotFound(let key, let context): return "\(key.stringValue) is missing\(path(context))"
    case DecodingError.typeMismatch(let type, let context): return "a value isn't \(type)\(path(context))"
    case DecodingError.valueNotFound(let type, let context): return "a \(type) is missing\(path(context))"
    case DecodingError.dataCorrupted(let context): return "\(context.debugDescription)\(path(context))"
    case BridgeError.missing: return "there's no setting of this name"
    default: return error.localizedDescription
    }
  }

  /// Settings of their own, in a domain of their own that's removed afterwards, so that checking changes nothing.
  @MainActor
  private struct Scratch {
    let name = "Swirl settings check \(UUID().uuidString)"
    let defaults: UserDefaults
    let settings: AppSettings

    init?() {
      guard let defaults = UserDefaults(suiteName: name) else { return nil }
      self.defaults = defaults
      settings = AppSettings(defaults: defaults)
    }

    func remove() { defaults.removePersistentDomain(forName: name) }
  }
}
