import Foundation
import ServerCore
import SwirlBridge

/// Checks every person's settings against the engine's own table before anything starts, so that a wrong name, a value of
/// the wrong kind or a table the engine can't read is said with its line, and nothing runs with half of the settings.
@MainActor
enum SettingsCheck {
  static func problems(_ settings: ServerSettings) -> [SettingsProblem] {
    guard let kinds = EngineHost.settingKinds() else { return [SettingsProblem(line: nil, "The engine's settings can't be looked at.")] }
    var problems: [SettingsProblem] = []
    var said: Set<String> = []
    func add(_ line: Int, _ text: String) {
      // [settings] is everyone's, so its problems would come once for each person.
      if said.insert("\(line) \(text)").inserted { problems.append(SettingsProblem(line: line, text)) }
    }
    for user in settings.users {
      var valid: [String: Any] = [:]
      for key in user.settings.keys {
        guard let value = user.settings[key] else { continue }
        let line = user.settings.line(of: key)
        guard let kind = kinds[key] else {
          add(line, "There's no setting \(key): the settings have the names of the Android bridge's settings.set (Docs/MOBILE.md).")
          continue
        }
        if let problem = ServerSettings.kindProblem(value, kind: kind.rawValue) {
          add(line, "\(key) \(problem).")
          continue
        }
        valid[key] = value.json
      }
      guard let json = try? JSONSerialization.data(withJSONObject: valid) else { continue }
      for (key, problem) in EngineHost.checkSettings(json).sorted(by: { $0.key < $1.key }) {
        add(user.settings.line(of: key), "\(key): \(problem).")
      }
    }
    return problems.sorted { ($0.line ?? 0) < ($1.line ?? 0) }
  }
}
