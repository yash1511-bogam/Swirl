import Foundation

/// Everything Swirl connects for. Each one asks the route before it connects, so a rule covers all of it and not only
/// the torrents. The raw values are kept in settings, so they never change.
public enum TrafficKind: String, Sendable, Hashable, Codable, CaseIterable, Identifiable {
  /// Connections to peers, by TCP or uTP.
  case outgoingPeers
  /// Peers that connect to this device, on the listening port.
  case incomingPeers
  case dht
  /// Local Peer Discovery's multicast on the local network.
  case localDiscovery
  /// HTTP and UDP trackers.
  case trackers
  /// Feeds, torrent files from links, and other small loads from the web.
  case web
  /// Cloud services over HTTPS.
  case cloud
  case sftp
  case ftp
  /// Shared folders on computers and NAS devices, with SMB.
  case smb
  /// yt-dlp and FFmpeg.
  case mediaTools
  /// Newer versions of yt-dlp.
  case mediaUpdates
  /// Video and audio that are played from the web while they load.
  case playback
  /// Preview pictures of videos.
  case thumbnails
  case appUpdates
  /// Links that are looked at before they're added.
  case linkPreviews
  /// Opening a port on the router (UPnP, NAT-PMP, PCP).
  case portMapping
  case webSeeds
  /// Ordinary downloads from web servers.
  case webDownloads
  /// The connection between Swirl and a Swirl Server or another device that controls it.
  case remoteControl

  public var id: String { rawValue }

  /// Where the simple settings show it.
  public var group: TrafficGroup {
    switch self {
    case .outgoingPeers, .incomingPeers, .dht, .localDiscovery, .portMapping, .webSeeds: .torrents
    case .trackers: .trackers
    case .web, .linkPreviews, .webDownloads: .web
    case .mediaTools, .mediaUpdates, .playback, .thumbnails: .video
    case .cloud, .sftp, .ftp, .smb: .cloud
    case .appUpdates, .remoteControl: .app
    }
  }

  /// Others connect to this device for it. A proxy can't carry that.
  public var isIncoming: Bool { self == .incomingPeers }

  /// It only talks to the local network or the router there. A proxy can't carry it, and outside the local network it means nothing.
  public var isLocalOnly: Bool { self == .localDiscovery || self == .portMapping }

  /// Its callers keep links from elsewhere away from this device and the same network unless the person typed the address
  /// (DownloadKit's `AddressGuard`, for web downloads and web seeds). The relay looks names up once more, so it keeps to that
  /// too (`LocalRelay.expect`). Any kind keeps to the internet for what a paired device that doesn't manage asked for from
  /// afar, such as yt-dlp for its video (`LocalRelay.access(for:keepingToTheInternet:)`, `Nearby`).
  public var keepsToTheInternet: Bool { self == .webDownloads || self == .webSeeds }

  /// The kinds that the engine loads with `URLSession` on Android. There, one proxy for the whole process has to do for all
  /// of them: see `RoutedURLSession`.
  public var usesSharedWebStack: Bool {
    switch self {
    case .web, .trackers, .cloud, .mediaUpdates, .webSeeds, .webDownloads, .linkPreviews: true
    default: false
    }
  }

  public var name: String {
    switch self {
    case .outgoingPeers: String(localized: "Connections to peers")
    case .incomingPeers: String(localized: "Connections from peers")
    case .dht: String(localized: "DHT")
    case .localDiscovery: String(localized: "Local Peer Discovery")
    case .trackers: String(localized: "Trackers")
    case .web: String(localized: "Feeds and links")
    case .cloud: String(localized: "Cloud services")
    case .sftp: String(localized: "SFTP")
    case .smb: String(localized: "SMB")
    case .ftp: String(localized: "FTP")
    case .mediaTools: String(localized: "Video and audio downloads")
    case .mediaUpdates: String(localized: "Updates of the video tools")
    case .playback: String(localized: "Playing from the web")
    case .thumbnails: String(localized: "Preview pictures")
    case .appUpdates: String(localized: "App updates")
    case .linkPreviews: String(localized: "Looking at links")
    case .portMapping: String(localized: "Port forwarding")
    case .webSeeds: String(localized: "Web seeds")
    case .webDownloads: String(localized: "Web downloads")
    case .remoteControl: String(localized: "Remote control")
    }
  }
}

/// The kinds of traffic as the simple settings show them.
public enum TrafficGroup: String, Sendable, Hashable, Codable, CaseIterable, Identifiable {
  case torrents, trackers, web, video, cloud, app

  public var id: String { rawValue }
  public var kinds: [TrafficKind] { TrafficKind.allCases.filter { $0.group == self } }

  public var name: String {
    switch self {
    case .torrents: String(localized: "Torrents")
    case .trackers: String(localized: "Trackers")
    case .web: String(localized: "Web and feeds")
    case .video: String(localized: "Video")
    case .cloud: String(localized: "Cloud")
    case .app: String(localized: "The app itself")
    }
  }
}

/// How the bytes travel. A proxy may carry one and not the other.
public enum Transport: String, Sendable, Hashable, Codable, CaseIterable {
  case tcp, udp
}
