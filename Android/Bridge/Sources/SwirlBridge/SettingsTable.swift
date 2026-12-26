import Foundation
import TorrentEngine

/// The settings by the names the app uses, which are the properties' own.
@MainActor
enum SettingsTable {
  private typealias Path<Value> = ReferenceWritableKeyPath<AppSettings, Value>

  private static let flags: [String: Path<Bool>] = [
    "showAddOptions": \.showAddOptions, "confirmRemoval": \.confirmRemoval, "startAutomatically": \.startAutomatically,
    "asksWhereToSave": \.asksWhereToSave, "randomizePort": \.randomizePort, "downloadLimitEnabled": \.downloadLimitEnabled,
    "uploadLimitEnabled": \.uploadLimitEnabled, "alternativeSpeedsEnabled": \.alternativeSpeedsEnabled, "scheduleEnabled": \.scheduleEnabled,
    "ratioLimitEnabled": \.ratioLimitEnabled, "seedTimeLimitEnabled": \.seedTimeLimitEnabled, "dhtEnabled": \.dhtEnabled, "pexEnabled": \.pexEnabled,
    "lpdEnabled": \.lpdEnabled, "localNetworkRequested": \.localNetworkRequested, "compactRows": \.compactRows, "showLiveActivity": \.showLiveActivity,
    "notifyOnCompletion": \.notifyOnCompletion, "playCompletionSound": \.playCompletionSound, "notifyOnErrors": \.notifyOnErrors,
    "widgetsIncludeCompleted": \.widgetsIncludeCompleted, "announceToAllTiers": \.announceToAllTiers,
  ]
  private static let numbers: [String: Path<Int>] = [
    "listenPort": \.listenPort, "maxConnections": \.maxConnections, "maxConnectionsPerTorrent": \.maxConnectionsPerTorrent, "uploadSlots": \.uploadSlots,
    "downloadLimit": \.downloadLimit, "uploadLimit": \.uploadLimit, "alternativeDownloadLimit": \.alternativeDownloadLimit,
    "alternativeUploadLimit": \.alternativeUploadLimit, "scheduleStart": \.scheduleStart, "scheduleEnd": \.scheduleEnd,
    "maxActiveDownloads": \.maxActiveDownloads, "maxActiveSeeds": \.maxActiveSeeds, "maxActiveTorrents": \.maxActiveTorrents,
    "seedTimeLimitMinutes": \.seedTimeLimitMinutes,
  ]

  static func all(_ settings: AppSettings) -> JSON.Object {
    var result: JSON.Object = flags.mapValues { settings[keyPath: $0] }
    for (name, path) in numbers { result[name] = settings[keyPath: path] }
    result["ratioLimit"] = settings.ratioLimit
    result["alternativeSpeedsFromSchedule"] = settings.alternativeSpeedsFromSchedule
    result["scheduleDays"] = settings.scheduleDays.sorted()
    result["encryption"] = settings.encryption.rawValue
    result["appearance"] = settings.appearance.rawValue
    result["downloadFolderPath"] = settings.downloadFolderPath
    if let cloud = settings.downloadCloud { result["downloadCloud"] = JSON.encode(cloud) }
    return result
  }

  static func set(_ values: JSON.Object, in settings: AppSettings) throws {
    for (name, value) in values {
      if let path = flags[name] {
        if let value = (value as? NSNumber)?.boolValue, settings[keyPath: path] != value { settings[keyPath: path] = value }
      } else if let path = numbers[name] {
        if let value = (value as? NSNumber)?.intValue, settings[keyPath: path] != value { settings[keyPath: path] = value }
      } else {
        switch name {
        case "ratioLimit": if let value = value as? NSNumber { settings.ratioLimit = value.doubleValue }
        case "scheduleDays": settings.scheduleDays = Set((value as? [Any] ?? []).compactMap { ($0 as? NSNumber)?.intValue })
        case "encryption": if let mode = (value as? String).flatMap(EncryptionMode.init(rawValue:)) { settings.encryption = mode }
        case "appearance": if let mode = (value as? String).flatMap(AppearancePreference.init(rawValue:)) { settings.appearance = mode }
        case "downloadFolderPath":
          if let path = value as? String {
            settings.downloadFolderPath = path
            settings.downloadCloud = nil
          }
        case "downloadCloud": settings.downloadCloud = value is NSNull ? nil : try JSON.decode(CloudLocation.self, value)
        default: throw BridgeError.missing(name)
        }
      }
    }
  }
}
