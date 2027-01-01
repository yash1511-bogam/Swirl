#if canImport(AppKit)
import AppKit
#else
import UIKit
#endif
import Foundation
import NetworkRoute
import Observation
import TorrentEngine

enum AppearancePreference: String, CaseIterable, Identifiable {
  case system, light, dark
  var id: String { rawValue }
  var title: String {
    switch self {
    case .system: String(localized: "System")
    case .light: String(localized: "Light")
    case .dark: String(localized: "Dark")
    }
  }
  #if os(macOS)
  var appearance: NSAppearance? {
    switch self {
    case .system: nil
    case .light: NSAppearance(named: .aqua)
    case .dark: NSAppearance(named: .darkAqua)
    }
  }
  #else
  var style: UIUserInterfaceStyle {
    switch self {
    case .system: .unspecified
    case .light: .light
    case .dark: .dark
    }
  }
  #endif
}

/// User preferences, persisted in UserDefaults and pushed to the engine when they change.
@Observable
@MainActor
final class AppSettings {
  @ObservationIgnored private let defaults: UserDefaults
  @ObservationIgnored var onEngineSettingsChange: (() -> Void)?
  /// The route goes to `NetworkRouter.shared`, not to the session: see RouteStore.swift.
  @ObservationIgnored var onRouteChange: (() -> Void)?

  // General
  var showAddOptions: Bool { didSet { save(showAddOptions, "showAddOptions") } }
  var confirmRemoval: Bool { didSet { save(confirmRemoval, "confirmRemoval") } }
  var startAutomatically: Bool { didSet { save(startAutomatically, "startAutomatically"); engineChanged() } }
  /// Swirl goes on without windows once the app has quit, from login to logout. Only the Mac has such a part
  /// (App/Integration/Background/BackgroundWork.swift, which reads the same key), and it's this Mac's choice, never a backup's.
  var keepsWorkingInBackground: Bool { didSet { save(keepsWorkingInBackground, "keepsWorkingInBackground") } }

  // Downloads
  /// Asks for a folder with every download instead of always using `downloadFolder`.
  var asksWhereToSave: Bool { didSet { save(asksWhereToSave, "asksWhereToSave") } }
  var downloadFolderPath: String { didSet { save(downloadFolderPath, "downloadFolderPath"); engineChanged() } }
  /// Set when downloads go to the cloud instead of `downloadFolder`.
  var downloadCloud: CloudLocation? { didSet { defaults.set(try? JSONEncoder().encode(downloadCloud), forKey: "downloadCloud") } }

  // Connection
  var listenPort: Int { didSet { save(listenPort, "listenPort"); engineChanged() } }
  var randomizePort: Bool { didSet { save(randomizePort, "randomizePort"); engineChanged() } }
  var maxConnections: Int { didSet { save(maxConnections, "maxConnections"); engineChanged() } }
  var maxConnectionsPerTorrent: Int { didSet { save(maxConnectionsPerTorrent, "maxConnectionsPerTorrent"); engineChanged() } }
  // The mode is saved with the number, so that a number set later doesn't make it look like one from before Automatic.
  var uploadSlots: Int { didSet { save(uploadSlots, "uploadSlots"); save(uploadSlotsAutomatic, "uploadSlotsAutomatic"); engineChanged() } }
  /// More upload slots than `uploadSlots` while the line has room for them (UploadSlots.swift); otherwise it's the most.
  var uploadSlotsAutomatic: Bool { didSet { save(uploadSlotsAutomatic, "uploadSlotsAutomatic"); engineChanged() } }
  var encryption: EncryptionMode { didSet { save(encryption.rawValue, "encryption"); engineChanged() } }
  /// TCP and uTP side by side, uTP first, or TCP alone. The apps offer `PeerTransportSettings.Mode.offered`.
  var peerTransport: PeerTransportSettings.Mode { didSet { save(peerTransport.rawValue, "peerTransport"); engineChanged() } }
  /// Opens the listening port on the router (PCP, NAT-PMP, UPnP). Like Local Peer Discovery, it waits for the local network step.
  var portMapping: Bool { didSet { save(portMapping, "portMapping"); engineChanged() } }
  /// While Swirl may only use the VPN, asks the VPN's own server for a port by NAT-PMP.
  var portMappingInVPN: Bool { didSet { save(portMappingInVPN, "portMappingInVPN"); engineChanged() } }

  // Bandwidth (KB/s; 0 = unlimited)
  var downloadLimitEnabled: Bool { didSet { save(downloadLimitEnabled, "downloadLimitEnabled"); engineChanged() } }
  var downloadLimit: Int { didSet { save(downloadLimit, "downloadLimit"); engineChanged() } }
  var uploadLimitEnabled: Bool { didSet { save(uploadLimitEnabled, "uploadLimitEnabled"); engineChanged() } }
  var uploadLimit: Int { didSet { save(uploadLimit, "uploadLimit"); engineChanged() } }
  var alternativeDownloadLimit: Int { didSet { save(alternativeDownloadLimit, "altDownloadLimit"); engineChanged() } }
  var alternativeUploadLimit: Int { didSet { save(alternativeUploadLimit, "altUploadLimit"); engineChanged() } }
  var alternativeSpeedsEnabled: Bool {
    didSet {
      save(alternativeSpeedsEnabled, "altSpeedsEnabled")
      alternativeSpeedsFromSchedule = false
      engineChanged()
    }
  }
  /// True while the schedule, rather than the person, has the alternative limits turned on.
  private(set) var alternativeSpeedsFromSchedule: Bool {
    didSet { save(alternativeSpeedsFromSchedule, "altSpeedsFromSchedule") }
  }

  // Queue
  /// Slow transfers, the order of seeds, time plans and conditions, as JSON with a version. The one schedule from before
  /// time plans, and the phones' own conditions, become part of it the first time (AppSettings+Queue.swift).
  var queue: QueueRules {
    didSet {
      if let data = Self.encoded(queue) { save(data, "queueRules") }
      engineChanged()
    }
  }
  var maxActiveDownloads: Int { didSet { save(maxActiveDownloads, "maxActiveDownloads"); engineChanged() } }
  var maxActiveSeeds: Int { didSet { save(maxActiveSeeds, "maxActiveSeeds"); engineChanged() } }
  var maxActiveTorrents: Int { didSet { save(maxActiveTorrents, "maxActiveTorrents"); engineChanged() } }
  var ratioLimitEnabled: Bool { didSet { save(ratioLimitEnabled, "ratioLimitEnabled"); engineChanged() } }
  var ratioLimit: Double { didSet { save(ratioLimit, "ratioLimit"); engineChanged() } }
  var seedTimeLimitEnabled: Bool { didSet { save(seedTimeLimitEnabled, "seedTimeLimitEnabled"); engineChanged() } }
  var seedTimeLimitMinutes: Int { didSet { save(seedTimeLimitMinutes, "seedTimeLimitMinutes"); engineChanged() } }

  // Privacy
  var dhtEnabled: Bool { didSet { save(dhtEnabled, "dhtEnabled"); engineChanged() } }
  var pexEnabled: Bool { didSet { save(pexEnabled, "pexEnabled"); engineChanged() } }
  var lpdEnabled: Bool { didSet { save(lpdEnabled, "lpdEnabled"); engineChanged() } }
  /// Local Peer Discovery waits until the person has seen why Swirl uses the local
  /// network, so the macOS permission prompt never appears without context.
  var localNetworkRequested: Bool { didSet { save(localNetworkRequested, "localNetworkRequested"); engineChanged() } }
  /// Which way each kind of traffic goes, as JSON. A proxy's password is never in it: it's in RouteStore's encrypted store.
  var route: RouteRules {
    didSet {
      if let data = try? JSONEncoder().encode(route) { save(data, "routeRules") }
      onRouteChange?()
    }
  }
  /// No app name, version, port or local discovery, and an ID of its own for each torrent.
  var lessToRecognize: Bool { didSet { save(lessToRecognize, "lessToRecognize"); engineChanged() } }

  // Appearance
  var appearance: AppearancePreference { didSet { save(appearance.rawValue, "appearance"); applyAppearance() } }
  var compactRows: Bool { didSet { save(compactRows, "compactRows") } }
  var showMenuBarItem: Bool { didSet { save(showMenuBarItem, "showMenuBarItem") } }
  /// The Live Activity shown while downloading (macOS 27.3 and later).
  var showLiveActivity: Bool { didSet { save(showLiveActivity, "showLiveActivity") } }
  var showDockProgress: Bool { didSet { save(showDockProgress, "showDockProgress") } }
  /// Face ID, Touch ID, a fingerprint or the device's code before Swirl's screens show. Only the screens: see `AppLock`.
  var locksApp: Bool { didSet { save(locksApp, "locksApp") } }
  /// iPhone and iPad: whether the library goes into the device's backups to iCloud or a computer. Off unless someone
  /// wants it; media on its way and the caches always stay out (`DataAtRest`). Other systems don't use it.
  var includesInDeviceBackups: Bool { didSet { save(includesInDeviceBackups, "includesInDeviceBackups") } }

  // Notifications
  var notifyOnCompletion: Bool { didSet { save(notifyOnCompletion, "notifyOnCompletion") } }
  var playCompletionSound: Bool { didSet { save(playCompletionSound, "playCompletionSound") } }
  var notifyOnErrors: Bool { didSet { save(notifyOnErrors, "notifyOnErrors") } }

  // Widgets
  var widgetsIncludeCompleted: Bool { didSet { save(widgetsIncludeCompleted, "widgetsIncludeCompleted") } }

  // Sleep
  /// When the device is kept from sleeping by itself: the Mac, Android's processor, or the screen of an iPhone or iPad.
  var keepAwake: KeepAwake { didSet { save(keepAwake.rawValue, "keepAwake") } }
  /// On battery, kept awake only while more than this is left, in percent: 0 is down to the end, 100 never.
  var keepAwakeBatteryLevel: Int { didSet { save(keepAwakeBatteryLevel, "keepAwakeBatteryLevel") } }

  // Advanced
  var announceToAllTiers: Bool { didSet { save(announceToAllTiers, "announceToAllTiers"); engineChanged() } }
  /// Reads finished downloads again from time to time and downloads what's damaged once more (D2).
  var regularChecks: Bool { didSet { save(regularChecks, "regularChecks"); engineChanged() } }
  /// How many days after its last check a finished download is checked again: one of `CheckSettings.intervals`.
  var regularCheckDays: Int { didSet { save(regularCheckDays, "regularCheckDays"); engineChanged() } }

  // Backups (see Backup.swift): a copy of the library every so many days when something changed, the last few of them,
  // in the app's own folder when the path is empty.
  var backsUpAutomatically: Bool { didSet { save(backsUpAutomatically, "backsUpAutomatically") } }
  var backupInterval: Int { didSet { save(backupInterval, "backupInterval") } }
  var backupCopies: Int { didSet { save(backupCopies, "backupCopies") } }
  var backupFolderPath: String { didSet { save(backupFolderPath, "backupFolderPath") } }

  // Categories, their rules and the files to leave out (see Categories.swift). Saved as JSON with a version.
  var categories: CategorySettings {
    didSet {
      defaults.set(try? JSONEncoder().encode(categories), forKey: "categorySettings")
      engineChanged()
    }
  }

  // Blocklists, how often they're loaded and the rules for clients that only take (AppSettings+Blocklists.swift). Saved as JSON.
  var blocklists: BlocklistSettings {
    didSet {
      defaults.set(try? JSONEncoder().encode(blocklists), forKey: "blocklistSettings")
      engineChanged()
    }
  }

  // Extra trackers, their list's address, and numbers for transfers that don't run (AppSettings+Trackers.swift). Saved as JSON.
  var trackers: TrackerSettings {
    didSet {
      defaults.set(try? JSONEncoder().encode(trackers), forKey: "trackerSettings")
      engineChanged()
    }
  }

  // Super seeding by itself and the upload speed that Swirl finds (AppSettings+Seeding.swift). Saved as JSON.
  var seeding: SeedingSettings {
    didSet {
      defaults.set(try? JSONEncoder().encode(seeding), forKey: "seedingSettings")
      engineChanged()
    }
  }

  // The buffer between downloading and uploading to the cloud, and the limit for uploads there. Saved as JSON.
  var cloudTransfers: CloudTransferSettings {
    didSet {
      defaults.set(try? JSONEncoder().encode(cloudTransfers), forKey: "cloudTransferSettings")
      engineChanged()
    }
  }

  // Seeding from the cloud once files arrived there, and the monthly limit for reading from each account. Saved as JSON.
  var cloudSeeding: CloudSeedingSettings {
    didSet {
      defaults.set(try? JSONEncoder().encode(cloudSeeding), forKey: "cloudSeedingSettings")
      engineChanged()
    }
  }

  // Reserving space, what's kept free, the folder for unfinished downloads and their ending (AppSettings+Disk.swift).
  var disk: DiskSettings {
    didSet {
      defaults.set(try? JSONEncoder().encode(disk), forKey: "diskSettings")
      engineChanged()
    }
  }

  // Folders that Swirl looks into for torrent files and magnet links (WatchedFolders.swift). Saved as JSON with a version.
  // The app looks into them, not the engine.
  var watchedFolders: WatchedFolderSettings {
    didSet { defaults.set(try? JSONEncoder().encode(watchedFolders), forKey: "watchedFolderSettings") }
  }

  init(defaults: UserDefaults = .standard) {
    self.defaults = defaults
    func bool(_ key: String, _ fallback: Bool) -> Bool { defaults.object(forKey: key) as? Bool ?? fallback }
    func int(_ key: String, _ fallback: Int) -> Int { defaults.object(forKey: key) as? Int ?? fallback }
    func double(_ key: String, _ fallback: Double) -> Double { defaults.object(forKey: key) as? Double ?? fallback }

    showAddOptions = bool("showAddOptions", true)
    confirmRemoval = bool("confirmRemoval", true)
    startAutomatically = bool("startAutomatically", true)
    keepsWorkingInBackground = bool("keepsWorkingInBackground", false)
    asksWhereToSave = bool("asksWhereToSave", false)
    downloadCloud = defaults.data(forKey: "downloadCloud").flatMap { try? JSONDecoder().decode(CloudLocation?.self, from: $0) }
    let folder = defaults.string(forKey: "downloadFolderPath") ?? FolderAccess.defaultDownloadsFolder.path
    #if os(macOS)
    downloadFolderPath = folder
    #else
    downloadFolderPath = AppContainer.current(folder)
    #endif
    listenPort = int("listenPort", 51413)
    randomizePort = bool("randomizePort", false)
    maxConnections = int("maxConnections", 400)
    maxConnectionsPerTorrent = int("maxConnectionsPerTorrent", 80)
    uploadSlots = int("uploadSlots", 6)
    // Before Automatic there was only the number: one the person set stays the most, and otherwise slots are Automatic.
    uploadSlotsAutomatic = bool("uploadSlotsAutomatic", defaults.object(forKey: "uploadSlots") == nil)
    encryption = EncryptionMode(rawValue: defaults.string(forKey: "encryption") ?? "") ?? .prefer
    peerTransport = PeerTransportSettings.Mode(rawValue: defaults.string(forKey: "peerTransport") ?? "").flatMap {
      PeerTransportSettings.Mode.offered.contains($0) ? $0 : nil
    } ?? .tcpAndUTP
    portMapping = bool("portMapping", true)
    portMappingInVPN = bool("portMappingInVPN", false)
    downloadLimitEnabled = bool("downloadLimitEnabled", false)
    downloadLimit = int("downloadLimit", 5_000)
    uploadLimitEnabled = bool("uploadLimitEnabled", false)
    uploadLimit = int("uploadLimit", 1_000)
    alternativeDownloadLimit = int("altDownloadLimit", 500)
    alternativeUploadLimit = int("altUploadLimit", 50)
    // Limits left on by the schedule start off; the engine turns them back on if it still applies.
    alternativeSpeedsEnabled = bool("altSpeedsEnabled", false) && !bool("altSpeedsFromSchedule", false)
    alternativeSpeedsFromSchedule = false
    // Time plans, or the schedule and the phones' conditions from before them.
    queue = Self.storedQueue(in: defaults)
    maxActiveDownloads = int("maxActiveDownloads", 5)
    maxActiveSeeds = int("maxActiveSeeds", 10)
    maxActiveTorrents = int("maxActiveTorrents", 15)
    ratioLimitEnabled = bool("ratioLimitEnabled", false)
    ratioLimit = double("ratioLimit", 2)
    seedTimeLimitEnabled = bool("seedTimeLimitEnabled", false)
    seedTimeLimitMinutes = int("seedTimeLimitMinutes", 24 * 60)
    dhtEnabled = bool("dhtEnabled", true)
    pexEnabled = bool("pexEnabled", true)
    lpdEnabled = bool("lpdEnabled", true)
    localNetworkRequested = bool("localNetworkRequested", false)
    route = Self.storedRoute(in: defaults)
    lessToRecognize = bool("lessToRecognize", false)
    appearance = AppearancePreference(rawValue: defaults.string(forKey: "appearance") ?? "") ?? .system
    compactRows = bool("compactRows", false)
    showMenuBarItem = bool("showMenuBarItem", true)
    showLiveActivity = bool("showLiveActivity", true)
    showDockProgress = bool("showDockProgress", true)
    locksApp = bool("locksApp", false)
    includesInDeviceBackups = bool("includesInDeviceBackups", false)
    notifyOnCompletion = bool("notifyOnCompletion", true)
    playCompletionSound = bool("playCompletionSound", true)
    notifyOnErrors = bool("notifyOnErrors", true)
    widgetsIncludeCompleted = bool("widgetsIncludeCompleted", true)
    #if os(iOS)
    // There only the screen can be kept on, which has to be asked for.
    let awake = KeepAwake.never
    #else
    let awake = KeepAwake.whileTransferring
    #endif
    keepAwake = KeepAwake(rawValue: defaults.string(forKey: "keepAwake") ?? "") ?? awake
    keepAwakeBatteryLevel = min(max(int("keepAwakeBatteryLevel", KeepAwake.standardBatteryLevel), 0), 100)
    announceToAllTiers = bool("announceToAllTiers", true)
    regularChecks = bool("regularChecks", false)
    regularCheckDays = min(max(int("regularCheckDays", CheckSettings.standardInterval), 1), 365)
    backsUpAutomatically = bool("backsUpAutomatically", true)
    backupInterval = min(max(int("backupInterval", 1), 1), 30)
    backupCopies = min(max(int("backupCopies", 5), 1), 50)
    backupFolderPath = defaults.string(forKey: "backupFolderPath") ?? ""
    // What can't be read is left as it is, so that a later version that wrote it can still read it.
    categories = defaults.data(forKey: "categorySettings").flatMap { try? JSONDecoder().decode(CategorySettings.self, from: $0) }?.tidied ?? CategorySettings()
    disk = Self.storedDisk(in: defaults)
    watchedFolders = defaults.data(forKey: "watchedFolderSettings").flatMap { try? JSONDecoder().decode(WatchedFolderSettings.self, from: $0) }?.tidied
      ?? WatchedFolderSettings()
    cloudTransfers = defaults.data(forKey: "cloudTransferSettings").flatMap { try? JSONDecoder().decode(CloudTransferSettings.self, from: $0) }?.tidied
      ?? CloudTransferSettings()
    cloudSeeding = defaults.data(forKey: "cloudSeedingSettings").flatMap { try? JSONDecoder().decode(CloudSeedingSettings.self, from: $0) }?.tidied
      ?? CloudSeedingSettings()
    blocklists = Self.storedBlocklists(in: defaults)
    trackers = Self.storedTrackers(in: defaults)
    seeding = Self.storedSeeding(in: defaults)
  }

  /// Mirrors a change the engine's schedule made, so every control shows the limits in effect.
  func scheduleChangedAlternativeSpeeds(to enabled: Bool) {
    alternativeSpeedsEnabled = enabled
    alternativeSpeedsFromSchedule = enabled
  }

  private func save(_ value: Any, _ key: String) { defaults.set(value, forKey: key) }
  private func engineChanged() { onEngineSettingsChange?() }

  func applyAppearance() {
    #if os(macOS)
    NSApp?.appearance = appearance.appearance
    #else
    for case let scene as UIWindowScene in UIApplication.shared.connectedScenes {
      for window in scene.windows { window.overrideUserInterfaceStyle = appearance.style }
    }
    #endif
  }

  var downloadFolder: URL { URL(filePath: downloadFolderPath, directoryHint: .isDirectory) }

  /// Where downloads go unless something else is chosen for them.
  var downloadLocation: SaveLocation {
    get { downloadCloud.map(SaveLocation.cloud) ?? .folder(downloadFolder) }
    set {
      switch newValue {
      case .folder(let url):
        downloadFolderPath = url.path
        downloadCloud = nil
      case .cloud(let location): downloadCloud = location
      }
    }
  }

  /// Where to save a download that's about to start: the place picked for it, the usual one, or the
  /// answer when the person wants to be asked. Nil means they cancelled.
  /// - Parameters:
  ///   - picked: The place shown with the download's options, which may still be the usual one.
  ///   - name: What's being downloaded, or nil for several things at once.
  func locationForDownload(picked: SaveLocation? = nil, named name: String?) -> SaveLocation? {
    if let picked, picked != downloadLocation { return picked }
    #if os(macOS)
    // Cloud folders are chosen beforehand: there's nothing on this Mac to pick from.
    guard asksWhereToSave, downloadCloud == nil else { return downloadLocation }
    return FolderAccess.choose(
      startingAt: downloadFolder,
      message: name.map { String(localized: "Choose where to save “\($0)”.") } ?? String(localized: "Choose where to save these downloads.")
    ).map(SaveLocation.folder)
    #else
    // Phones can't stop to ask here. Whatever adds the download has asked already.
    return downloadLocation
    #endif
  }

  /// The engine's configuration derived from these preferences.
  var sessionConfiguration: SessionConfiguration {
    var c = SessionConfiguration(downloadDirectory: downloadFolder)
    c.listenPort = UInt16(clamping: listenPort)
    c.randomizePortOnLaunch = randomizePort
    c.maxConnections = maxConnections
    c.maxConnectionsPerTorrent = maxConnectionsPerTorrent
    c.uploadSlotsPerTorrent = uploadSlots
    c.uploadSlotsAutomatic = uploadSlotsAutomatic
    c.encryption = encryption
    c.transports = PeerTransportSettings(mode: peerTransport)
    // In KB/s here and bytes in the engine. A number typed or sent from afar may be too large to multiply.
    func bytes(_ kilobytes: Int) -> Int { kilobytes.multipliedReportingOverflow(by: 1024).overflow ? Int.max : kilobytes * 1024 }
    c.downloadLimit = downloadLimitEnabled && downloadLimit > 0 ? bytes(downloadLimit) : nil
    c.uploadLimit = uploadLimitEnabled && uploadLimit > 0 ? bytes(uploadLimit) : nil
    c.alternativeDownloadLimit = alternativeDownloadLimit > 0 ? bytes(alternativeDownloadLimit) : nil
    c.alternativeUploadLimit = alternativeUploadLimit > 0 ? bytes(alternativeUploadLimit) : nil
    c.alternativeSpeedsEnabled = alternativeSpeedsEnabled
    c.queue = queue.tidied
    c.maxActiveDownloads = maxActiveDownloads
    c.maxActiveSeeds = maxActiveSeeds
    c.maxActiveTorrents = maxActiveTorrents
    c.defaultRatioLimit = ratioLimitEnabled ? ratioLimit : nil
    c.defaultSeedTimeLimitMinutes = seedTimeLimitEnabled ? seedTimeLimitMinutes : nil
    c.dhtEnabled = dhtEnabled
    c.pexEnabled = pexEnabled
    c.lpdEnabled = lpdEnabled && localNetworkRequested
    // Asking the router is local network access too, so it also waits until the person has seen why.
    c.portMapping = PortMappingSettings(isEnabled: portMapping && localNetworkRequested, allowsInsideVPN: portMappingInVPN)
    // The module's name, because the iPhone's settings page has a view of this name.
    c.privacy = TorrentEngine.PrivacySettings(lessToRecognize: lessToRecognize)
    c.startTorrentsAutomatically = startAutomatically
    c.announceToAllTiers = announceToAllTiers
    c.memory = MemorySettings(deviceClass: memoryClass, limit: Self.memoryLimit)
    c.categories = categories
    c.disk = disk.tidied
    c.cloud = cloudTransfers.tidied
    c.cloudSeeding = cloudSeeding.tidied
    c.blocklists = blocklists.tidied
    c.trackers = trackers.tidied
    c.seeding = seeding
    c.checking = CheckSettings(isRegular: regularChecks, intervalDays: regularCheckDays).tidied
    return c
  }

  /// What kind of device this is, for how much memory transfers may use. The Android app says it when its engine starts.
  static var deviceClass: MemoryClass?
  /// The most transfers may use, in bytes, where a server shares its memory between the engines of several people.
  static var memoryLimit: Int?

  private var memoryClass: MemoryClass {
    if let known = Self.deviceClass { return known }
    #if os(macOS)
    return .desktop
    #elseif os(iOS)
    return UIDevice.current.userInterfaceIdiom == .pad ? .tablet : .phone
    #else
    return .phone
    #endif
  }
}

#if canImport(Darwin)
/// Keeps access to folders the user chose, across launches, inside the App Sandbox.
enum FolderAccess {
  private static let key = "folderBookmarks"

  static var defaultDownloadsFolder: URL {
    #if os(macOS)
    FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0].resolvingSymlinksInPath()
    #else
    // What the Files app shows as Swirl's folder.
    URL.documentsDirectory
    #endif
  }

  #if os(macOS)
  private static let creation: URL.BookmarkCreationOptions = .withSecurityScope
  private static let resolution: URL.BookmarkResolutionOptions = .withSecurityScope
  #else
  // Folders from the document picker always come with their access.
  private static let creation: URL.BookmarkCreationOptions = []
  private static let resolution: URL.BookmarkResolutionOptions = []
  #endif

  /// Saves a security-scoped bookmark for a folder chosen in an open panel.
  @MainActor
  static func remember(_ url: URL) {
    #if !os(macOS)
    // It has to be open before its bookmark can be made.
    _ = url.startAccessingSecurityScopedResource()
    #endif
    guard let bookmark = try? url.bookmarkData(options: creation, includingResourceValuesForKeys: nil, relativeTo: nil)
    else { return }
    var all = UserDefaults.standard.dictionary(forKey: key) as? [String: Data] ?? [:]
    all[url.path] = bookmark
    UserDefaults.standard.set(all, forKey: key)
    #if os(macOS)
    _ = url.startAccessingSecurityScopedResource()
    #endif
  }

  /// Opens something the person picked again after the app was closed. Nil if there's no access to keep.
  static func bookmark(for url: URL) -> Data? { try? url.bookmarkData(options: creation, includingResourceValuesForKeys: nil, relativeTo: nil) }

  static func open(_ bookmark: Data) -> URL? {
    var stale = false
    guard let url = try? URL(resolvingBookmarkData: bookmark, options: resolution, relativeTo: nil, bookmarkDataIsStale: &stale) else { return nil }
    _ = url.startAccessingSecurityScopedResource()
    return url
  }

  #if os(macOS)
  /// Asks for a folder and remembers access to it.
  @MainActor
  static func choose(startingAt folder: URL, message: String? = nil) -> URL? {
    let panel = NSOpenPanel()
    if let message { panel.message = message }
    panel.canChooseDirectories = true
    panel.canChooseFiles = false
    panel.canCreateDirectories = true
    panel.directoryURL = folder
    panel.prompt = String(localized: "Choose")
    guard panel.runModal() == .OK, let url = panel.url else { return nil }
    remember(url)
    return url
  }
  #endif

  /// Re-opens access to every remembered folder. Call once at launch.
  static func restoreAccess() {
    let all = UserDefaults.standard.dictionary(forKey: key) as? [String: Data] ?? [:]
    for (_, bookmark) in all {
      var stale = false
      if let url = try? URL(resolvingBookmarkData: bookmark, options: resolution, relativeTo: nil, bookmarkDataIsStale: &stale) {
        _ = url.startAccessingSecurityScopedResource()
      }
    }
  }
}
#endif
