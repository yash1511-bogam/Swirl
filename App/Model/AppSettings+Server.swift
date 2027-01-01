import Foundation
import NetworkRoute
import RemoteKit
import RemoteModel
import TorrentEngine

/// A paired server's own settings in a copy of `AppSettings` (ServerMirror.swift), by the names and in the form of the bridge's
/// `settings.get` and `settings.set` (Android/Bridge/Sources/SwirlBridge/SettingsTable.swift). Only the server's settings are
/// here (`RemoteSettings`); this device's own never leave it.
extension AppSettings {
  private typealias Path<Value> = ReferenceWritableKeyPath<AppSettings, Value>

  // The alternative speeds' schedule from before time plans isn't among them: it's one of the time plans (`queue`).
  private static let serverFlags: [String: Path<Bool>] = [
    "startAutomatically": \.startAutomatically, "randomizePort": \.randomizePort, "downloadLimitEnabled": \.downloadLimitEnabled,
    "uploadLimitEnabled": \.uploadLimitEnabled, "alternativeSpeedsEnabled": \.alternativeSpeedsEnabled,
    "ratioLimitEnabled": \.ratioLimitEnabled, "seedTimeLimitEnabled": \.seedTimeLimitEnabled, "dhtEnabled": \.dhtEnabled, "pexEnabled": \.pexEnabled,
    "lpdEnabled": \.lpdEnabled, "announceToAllTiers": \.announceToAllTiers, "portMapping": \.portMapping, "portMappingInVPN": \.portMappingInVPN,
    "lessToRecognize": \.lessToRecognize, "regularChecks": \.regularChecks, "superSeedsAutomatically": \.superSeedsAutomatically,
    "findsUploadSpeed": \.findsUploadSpeed, "uploadSlotsAutomatic": \.uploadSlotsAutomatic, "backsUpAutomatically": \.backsUpAutomatically,
  ]
  private static let serverNumbers: [String: Path<Int>] = [
    "listenPort": \.listenPort, "maxConnections": \.maxConnections, "maxConnectionsPerTorrent": \.maxConnectionsPerTorrent, "uploadSlots": \.uploadSlots,
    "downloadLimit": \.downloadLimit, "uploadLimit": \.uploadLimit, "alternativeDownloadLimit": \.alternativeDownloadLimit,
    "alternativeUploadLimit": \.alternativeUploadLimit,
    "maxActiveDownloads": \.maxActiveDownloads, "maxActiveSeeds": \.maxActiveSeeds, "maxActiveTorrents": \.maxActiveTorrents,
    "seedTimeLimitMinutes": \.seedTimeLimitMinutes, "regularCheckDays": \.regularCheckDays, "backupInterval": \.backupInterval, "backupCopies": \.backupCopies,
  ]

  /// The server's settings as this copy has them, in the bridge's form: what `settings.set` takes.
  func serverValues() -> [String: JSONValue] {
    var values: [String: JSONValue] = [:]
    for (name, path) in Self.serverFlags { values[name] = .bool(self[keyPath: path]) }
    for (name, path) in Self.serverNumbers { values[name] = .integer(Int64(self[keyPath: path])) }
    values["ratioLimit"] = JSONValue(ratioLimit)
    values["encryption"] = .string(encryption.rawValue)
    values["peerTransport"] = .string(peerTransport.rawValue)
    values["downloadFolderPath"] = .string(downloadFolderPath)
    // A path on the server; empty is the folder the server keeps its automatic backups in by itself.
    values["backupFolderPath"] = .string(backupFolderPath)
    if let downloadCloud, let cloud = ServerMirror.json(downloadCloud) { values["downloadCloud"] = cloud }
    // Categories go by their own methods and state (ServerMirror+Lists.swift), so that two devices don't save over each other.
    // The route never carries the proxy's password: that goes with `route.setProxy` (ServerMirror+Pages.swift).
    for (name, value) in [
      ("disk", ServerMirror.json(disk)), ("cloudTransfers", ServerMirror.json(cloudTransfers)),
      ("cloudSeeding", ServerMirror.json(cloudSeeding)), ("trackers", ServerMirror.json(trackers)), ("blocklists", ServerMirror.json(blocklists)),
      ("queue", ServerMirror.json(queue)), ("route", ServerMirror.json(route)), ("watchedFolders", ServerMirror.json(watchedFolders)),
    ] {
      if let value { values[name] = value }
    }
    return values
  }

  /// Puts in the server's settings. What's missing or can't be read stays as it is; only what differs is set, so that the
  /// pages don't see changes that aren't any.
  func take(server values: [String: JSONValue]) {
    for (name, path) in Self.serverFlags {
      if let flag = values[name]?.boolValue, self[keyPath: path] != flag { self[keyPath: path] = flag }
    }
    for (name, path) in Self.serverNumbers {
      if let number = values[name]?.intValue, self[keyPath: path] != number { self[keyPath: path] = number }
    }
    // A server from before Automatic upload slots has the number as the most.
    if values["uploadSlotsAutomatic"] == nil, values["uploadSlots"] != nil, uploadSlotsAutomatic { uploadSlotsAutomatic = false }
    // The server's schedule turned them on, not a person.
    if values["alternativeSpeedsFromSchedule"]?.boolValue == true, !alternativeSpeedsFromSchedule {
      scheduleChangedAlternativeSpeeds(to: values["alternativeSpeedsEnabled"]?.boolValue ?? alternativeSpeedsEnabled)
    }
    if let ratio = values["ratioLimit"]?.doubleValue, ratio.isFinite, ratio != ratioLimit { ratioLimit = ratio }
    if let mode = values["encryption"]?.stringValue.flatMap(EncryptionMode.init(rawValue:)), mode != encryption { encryption = mode }
    if let mode = values["peerTransport"]?.stringValue.flatMap(PeerTransportSettings.Mode.init(rawValue:)), mode != peerTransport { peerTransport = mode }
    // A path on the server: shown, never opened here.
    if let path = values["downloadFolderPath"]?.stringValue, path != downloadFolderPath { downloadFolderPath = path }
    let cloud = values["downloadCloud"].flatMap { Self.decoded(CloudLocation.self, $0) }
    if cloud != downloadCloud { downloadCloud = cloud }
    if let value = values["disk"].flatMap({ Self.decoded(DiskSettings.self, $0) })?.tidied, value != disk { disk = value }
    if let value = values["cloudTransfers"].flatMap({ Self.decoded(CloudTransferSettings.self, $0) })?.tidied, value != cloudTransfers { cloudTransfers = value }
    if let value = values["cloudSeeding"].flatMap({ Self.decoded(CloudSeedingSettings.self, $0) })?.tidied, value != cloudSeeding { cloudSeeding = value }
    if let value = values["trackers"].flatMap({ Self.decoded(TrackerSettings.self, $0) })?.tidied, value != trackers { trackers = value }
    if let value = values["blocklists"].flatMap({ Self.decoded(BlocklistSettings.self, $0) })?.tidied, value != blocklists { blocklists = value }
    if let value = values["queue"].flatMap({ Self.decoded(QueueRules.self, $0) })?.tidied, value != queue { queue = value }
    if let value = values["route"].flatMap({ Self.decoded(RouteRules.self, $0) })?.tidied, value != route { route = value }
    if let value = values["watchedFolders"].flatMap({ Self.decoded(WatchedFolderSettings.self, $0) })?.tidied, value != watchedFolders { watchedFolders = value }
    if let path = values["backupFolderPath"]?.stringValue, path != backupFolderPath { backupFolderPath = path }
  }

  private static func decoded<T: Decodable>(_ type: T.Type, _ value: JSONValue) -> T? {
    try? JSONDecoder.seconds.decode(type, from: value.serialized)
  }

  // MARK: This device's own

  private static let deviceFlags: [Path<Bool>] = [
    \.compactRows, \.showLiveActivity, \.showMenuBarItem, \.showDockProgress, \.locksApp, \.notifyOnCompletion, \.playCompletionSound, \.notifyOnErrors,
    \.widgetsIncludeCompleted, \.localNetworkRequested, \.keepsWorkingInBackground, \.showAddOptions, \.confirmRemoval, \.asksWhereToSave,
    \.includesInDeviceBackups,
  ]
  private static let deviceNumbers: [Path<Int>] = [\.keepAwakeBatteryLevel]

  /// This device's own settings (`RemoteSettings.deviceKeys`) from another copy: a server's copy takes them from this device's,
  /// so that the pages it's shown on show them, and gives back what the person changed there. Only what differs is set. The
  /// queue, route, watched folders and automatic backups are the server's in its copy, so they never go either way.
  func copyDeviceSettings(from other: AppSettings) {
    for path in Self.deviceFlags where self[keyPath: path] != other[keyPath: path] { self[keyPath: path] = other[keyPath: path] }
    for path in Self.deviceNumbers where self[keyPath: path] != other[keyPath: path] { self[keyPath: path] = other[keyPath: path] }
    if appearance != other.appearance { appearance = other.appearance }
    if keepAwake != other.keepAwake { keepAwake = other.keepAwake }
  }

  /// Reads each of this device's own settings, for watching them.
  func readDeviceSettings() {
    for path in Self.deviceFlags { _ = self[keyPath: path] }
    for path in Self.deviceNumbers { _ = self[keyPath: path] }
    _ = (appearance, keepAwake)
  }
}
