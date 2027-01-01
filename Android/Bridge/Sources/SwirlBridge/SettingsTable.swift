import Foundation
import NetworkRoute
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
    "portMapping": \.portMapping, "portMappingInVPN": \.portMappingInVPN, "lessToRecognize": \.lessToRecognize,
    "regularChecks": \.regularChecks, "superSeedsAutomatically": \.superSeedsAutomatically, "findsUploadSpeed": \.findsUploadSpeed,
    "locksApp": \.locksApp, "uploadSlotsAutomatic": \.uploadSlotsAutomatic,
  ]
  private static let numbers: [String: Path<Int>] = [
    "listenPort": \.listenPort, "maxConnections": \.maxConnections, "maxConnectionsPerTorrent": \.maxConnectionsPerTorrent, "uploadSlots": \.uploadSlots,
    "downloadLimit": \.downloadLimit, "uploadLimit": \.uploadLimit, "alternativeDownloadLimit": \.alternativeDownloadLimit,
    "alternativeUploadLimit": \.alternativeUploadLimit, "scheduleStart": \.scheduleStart, "scheduleEnd": \.scheduleEnd,
    "maxActiveDownloads": \.maxActiveDownloads, "maxActiveSeeds": \.maxActiveSeeds, "maxActiveTorrents": \.maxActiveTorrents,
    "seedTimeLimitMinutes": \.seedTimeLimitMinutes, "regularCheckDays": \.regularCheckDays,
  ]

  static func all(_ settings: AppSettings) -> JSON.Object {
    var result: JSON.Object = flags.mapValues { settings[keyPath: $0] }
    for (name, path) in numbers { result[name] = settings[keyPath: path] }
    result["ratioLimit"] = settings.ratioLimit
    result["alternativeSpeedsFromSchedule"] = settings.alternativeSpeedsFromSchedule
    result["scheduleDays"] = settings.scheduleDays.sorted()
    result["encryption"] = settings.encryption.rawValue
    result["peerTransport"] = settings.peerTransport.rawValue
    result["appearance"] = settings.appearance.rawValue
    result["keepAwake"] = settings.keepAwake.rawValue
    result["keepAwakeBatteryLevel"] = settings.keepAwakeBatteryLevel
    result["downloadFolderPath"] = settings.downloadFolderPath
    if let cloud = settings.downloadCloud { result["downloadCloud"] = JSON.encode(cloud) }
    result["categories"] = JSON.encode(settings.categories)
    result["queue"] = JSON.encode(settings.queue)
    result["route"] = JSON.encode(settings.route)
    result["disk"] = JSON.encode(settings.disk)
    result["cloudTransfers"] = JSON.encode(settings.cloudTransfers)
    result["cloudSeeding"] = JSON.encode(settings.cloudSeeding)
    result["trackers"] = JSON.encode(settings.trackers)
    result["blocklists"] = JSON.encode(settings.blocklists)
    result["backsUpAutomatically"] = settings.backsUpAutomatically
    result["backupInterval"] = settings.backupInterval
    result["backupCopies"] = settings.backupCopies
    result["backupFolderPath"] = settings.backupFolderPath
    result["watchedFolders"] = JSON.encode(settings.watchedFolders)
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
        // Only what the apps offer: "Only uTP" is for tests.
        case "peerTransport":
          if let mode = (value as? String).flatMap(PeerTransportSettings.Mode.init(rawValue:)), PeerTransportSettings.Mode.offered.contains(mode) {
            settings.peerTransport = mode
          }
        case "appearance": if let mode = (value as? String).flatMap(AppearancePreference.init(rawValue:)) { settings.appearance = mode }
        case "keepAwake": if let choice = (value as? String).flatMap(KeepAwake.init(rawValue:)) { settings.keepAwake = choice }
        case "keepAwakeBatteryLevel": if let level = (value as? NSNumber)?.intValue { settings.keepAwakeBatteryLevel = min(max(level, 0), 100) }
        case "downloadFolderPath":
          if let path = value as? String {
            settings.downloadFolderPath = path
            settings.downloadCloud = nil
          }
        case "downloadCloud": settings.downloadCloud = value is NSNull ? nil : try JSON.decode(CloudLocation.self, value)
        case "categories": settings.categories = try JSON.decode(CategorySettings.self, value).tidied
        case "queue": settings.queue = try JSON.decode(QueueRules.self, value).tidied
        // Proxy passwords never come this way: they go to the encrypted store with `route.setProxy`.
        case "route": settings.route = try JSON.decode(RouteRules.self, value).tidied
        case "disk": settings.disk = try JSON.decode(DiskSettings.self, value).tidied
        case "cloudTransfers": settings.cloudTransfers = try JSON.decode(CloudTransferSettings.self, value).tidied
        case "cloudSeeding": settings.cloudSeeding = try JSON.decode(CloudSeedingSettings.self, value).tidied
        case "trackers": settings.trackers = try JSON.decode(TrackerSettings.self, value).tidied
        case "blocklists": settings.blocklists = try JSON.decode(BlocklistSettings.self, value).tidied
        case "watchedFolders": settings.watchedFolders = try JSON.decode(WatchedFolderSettings.self, value).tidied
        case "backsUpAutomatically": if let on = (value as? NSNumber)?.boolValue, on != settings.backsUpAutomatically { settings.backsUpAutomatically = on }
        case "backupInterval": if let days = (value as? NSNumber)?.intValue { settings.backupInterval = min(max(days, 1), 30) }
        case "backupCopies": if let count = (value as? NSNumber)?.intValue { settings.backupCopies = min(max(count, 1), 50) }
        // An empty one is the app's own folder, and so is a null: other devices can't name an empty path (RemoteKit's Rights.swift).
        case "backupFolderPath":
          if value is NSNull { settings.backupFolderPath = "" } else if let path = value as? String { settings.backupFolderPath = path }
        default: throw BridgeError.missing(name)
        }
      }
    }
  }
}
