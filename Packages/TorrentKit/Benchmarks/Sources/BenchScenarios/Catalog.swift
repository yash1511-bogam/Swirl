import BenchKit
import BenchSwarm
import Foundation
import TorrentEngine

/// The fixed scenarios, described in Docs/PERFORMANCE.md.
public enum ScenarioName: String, CaseIterable, Codable, Sendable {
  case fastSeed = "fast-seed"
  case fastSeedEncrypted = "fast-seed-encrypted"
  case slowPeers = "slow-peers"
  case idleSeeds = "idle-seeds"
  case seedingTo100 = "seeding-to-100"
  case smallFiles = "small-files"
  case playback
  case cloud
  case check
  case coldStart = "cold-start"
  case utpSpeed = "utp-speed"
  case webDownload = "web-download"
  case webNetworkChange = "web-network-change"

  public var title: String {
    switch self {
    case .fastSeed: "One fast seed"
    case .fastSeedEncrypted: "One fast seed, encrypted"
    case .slowPeers: "200 slow peers"
    case .idleSeeds: "1,000 idle seeds"
    case .seedingTo100: "Seeding to 100"
    case .smallFiles: "Many small files"
    case .playback: "Playing while downloading"
    case .cloud: "Straight to the cloud"
    case .check: "A check of 100 GB"
    case .coldStart: "A cold start with 5,000 transfers"
    case .utpSpeed: "uTP beside TCP"
    case .webDownload: "A web download beside aria2"
    case .webNetworkChange: "A web download through a change of network"
    }
  }

  /// The scenarios qBittorrent and Transmission can run as well: only these work the same through their interfaces.
  public var isComparable: Bool { [.fastSeed, .slowPeers, .smallFiles, .seedingTo100].contains(self) }
}

public enum Size: String, Codable, Sendable, CaseIterable {
  /// What the numbers in Docs/PERFORMANCE.md are measured with.
  case full
  /// Smaller and shorter, for trying a change. Only compared with quick runs.
  case quick
}

public struct ScenarioOptions: Sendable {
  public var size: Size
  /// The line between the simulated peers and the client, for downloading and seeding. Nil for as fast as this Mac goes.
  public var line: LineProfile?
  public var checkData: ContentGenerator.Kind
  /// Peers through a tracker instead of directly, the only way that works for every client.
  public var viaTracker: Bool

  public init(size: Size, line: LineProfile? = nil, checkData: ContentGenerator.Kind = .zeros, viaTracker: Bool = false) {
    self.size = size
    self.line = line
    self.checkData = checkData
    self.viaTracker = viaTracker
  }
}

/// How a player behaves, for playing while downloading.
public struct PlayerPlan: Codable, Sendable, Hashable {
  /// Bytes from the start that a player wants before it begins.
  public var buffer: Int
  /// Bytes per second while it plays.
  public var bitrate: Int
  /// How long it plays before it jumps, and after.
  public var playSeconds: Double
  /// Where it jumps to, as a fraction of the file.
  public var seekTo: Double
}

/// Everything about one scenario: its content, its peers, what the engine does, and what's measured.
public struct Scenario: Sendable {
  public var name: ScenarioName
  public var variant: String
  public var fixture: FixtureSpec?
  public var peers: [PeerProfile] = []
  public var line: LineProfile?
  public var viaTracker = false
  public var role: SubjectPlan.Role
  public var engine = EngineSettings()
  public var library: LibraryKind?
  /// How many transfers the opened library has.
  public var expected: Int?
  /// Time before the measured window starts, for scenarios measured over a window.
  public var warmUp: Double = 0
  public var window: Double = 0
  /// Time after the work, in which lasting memory is measured.
  public var settle: Double
  public var timeout: Double
  public var cloudRate: Int?
  public var player: PlayerPlan?
  /// Whether simulated leechers check what they get.
  public var verify = false
  /// What a run writes to the disk, so that there's room for it before it starts.
  public var space: Int64 = 0
  /// For `utp-speed`: the kinds of connection the download is made with, one after the other, from a seeding Swirl engine
  /// in a process of its own instead of the simulated peers, which only speak TCP.
  public var transports: [PeerTransportSettings.Mode] = []
  /// For the web downloads: the server and what happens on the way.
  public var web: WebScenario?
  /// Goals of the roadmap that the run's numbers have to reach (Targets.swift).
  public var targets: [BenchTarget] = []
}

public enum Catalog {
  static let mib: Int64 = 1 << 20

  public static func make(_ name: ScenarioName, options: ScenarioOptions) -> Scenario {
    let full = options.size == .full
    let settle: Double = full ? 10 : 5
    var variant: [String] = []
    var scenario: Scenario
    switch name {
    case .fastSeed, .fastSeedEncrypted:
      let encrypted = name == .fastSeedEncrypted
      let size = (encrypted ? (full ? 1_024 : 256) : (full ? 4_096 : 512)) * mib
      let fixture = FixtureSpec.single(encrypted ? "Fast seed, encrypted.bin" : "Fast seed.bin", length: size, seed: 1)
      scenario = Scenario(name: name, variant: "", fixture: fixture, role: .download, settle: settle, timeout: full ? 900 : 300)
      scenario.peers = [PeerProfile(role: .seed, encryption: encrypted)]
      if encrypted { scenario.engine.encryption = EncryptionMode.require.rawValue }
      scenario.space = size
    case .slowPeers:
      let size = (full ? 768 : 128) * mib
      scenario = Scenario(name: name, variant: "", fixture: .single("Slow peers.bin", length: size, seed: 2), role: .download, settle: settle,
        timeout: full ? 1_200 : 300)
      scenario.peers = slowPeers(200)
      scenario.engine.maxConnectionsPerTorrent = 250
      scenario.engine.maxConnections = 500
      scenario.space = size
    case .idleSeeds:
      let count = full ? 1_000 : 200
      scenario = Scenario(name: name, variant: "", role: .idle, settle: 0, timeout: 900)
      scenario.library = .idleSeeds(count: count)
      scenario.expected = count
      scenario.engine.maxActiveSeeds = count
      scenario.engine.maxActiveTorrents = count
      scenario.warmUp = full ? 30 : 10
      scenario.window = full ? 60 : 20
    case .seedingTo100:
      let fixture = FixtureSpec.single("Seeding.bin", length: (full ? 4_096 : 1_024) * mib, seed: 3)
      scenario = Scenario(name: name, variant: "", fixture: fixture, role: .seed, settle: 0, timeout: 600)
      scenario.library = .seed(fixture)
      scenario.expected = 1
      scenario.peers = Array(repeating: PeerProfile(role: .leecher), count: 100)
      scenario.engine.maxConnectionsPerTorrent = 150
      scenario.engine.maxConnections = 400
      scenario.warmUp = 5
      scenario.window = full ? 45 : 15
    case .smallFiles:
      let fixture = smallFiles(full ? 10_000 : 2_000)
      scenario = Scenario(name: name, variant: "", fixture: fixture, role: .download, settle: settle, timeout: full ? 900 : 300)
      scenario.peers = [PeerProfile(role: .seed)]
      scenario.space = fixture.totalSize
    case .playback:
      let size = (full ? 2_048 : 512) * mib
      scenario = Scenario(name: name, variant: "", fixture: .single("Film.mp4", length: size, seed: 4), role: .playback, settle: settle, timeout: 300)
      // A good home line: a player has to get the right pieces first to start quickly.
      scenario.peers = [PeerProfile(role: .seed, rate: 12 << 20, latencyMs: 30)]
      scenario.player = PlayerPlan(buffer: 4 << 20, bitrate: 1 << 20, playSeconds: full ? 20 : 8, seekTo: 0.6)
      scenario.space = size
    case .cloud:
      let size = (full ? 2_048 : 512) * mib
      let files = (1...4).map { FixtureSpec.File(path: ["Season 1", "Episode \($0).mkv"], length: size / 4) }
      let fixture = FixtureSpec(name: "Series", files: files, pieceLength: TorrentCreator.recommendedPieceLength(totalSize: size), seed: 5)
      scenario = Scenario(name: name, variant: "", fixture: fixture, role: .cloud, settle: settle, timeout: full ? 900 : 300)
      scenario.peers = [PeerProfile(role: .seed)]
      // An upload at 270 Mbit/s: slower than the download, as it is for most people, so the engine has to hold back.
      scenario.cloudRate = 32 << 20
    case .check:
      let size = (full ? 102_400 : 8_192) * mib
      let fixture = FixtureSpec.single("Check.bin", length: size, content: options.checkData, seed: 6)
      scenario = Scenario(name: name, variant: "", fixture: fixture, role: .check, settle: settle, timeout: full ? 3_600 : 600)
      scenario.library = .check(fixture)
      scenario.expected = 1
      if options.checkData == .random {
        variant.append("random data")
        scenario.space = size
      }
    case .coldStart:
      let count = full ? 5_000 : 1_000
      scenario = Scenario(name: name, variant: "", role: .open, settle: settle, timeout: 300)
      scenario.library = .transfers(count: count)
      scenario.expected = count
    case .utpSpeed:
      // On a good line of 1 Gbit/s, as the roadmap has it: the downloading engine is held to it, the same for both kinds.
      let size = (full ? 2_048 : 512) * mib
      let fixture = FixtureSpec.single("uTP beside TCP.bin", length: size, seed: 11)
      scenario = Scenario(name: name, variant: "", fixture: fixture, role: .download, settle: settle, timeout: full ? 900 : 300)
      variant.append("line 1gbit")
      scenario.library = .seed(fixture)
      scenario.transports = [.onlyTCP, .onlyUTP]
      scenario.engine.downloadLimit = 125_000_000
      scenario.space = 2 * size
      scenario.targets = [BenchTarget("utpShare", .atLeast, 80, unit: "%", source: "at least 80 % of TCP's speed on a good line")]
    case .webDownload:
      let size = (full ? 1_024 : 256) * mib
      scenario = Scenario(name: name, variant: "", role: .web, settle: settle, timeout: full ? 600 : 300)
      variant.append("8 connections")
      scenario.web = WebScenario(size: size, seed: 12, connections: 8, rate: 8 << 20, changeAt: nil)
      scenario.space = 2 * size
      // As fast as aria2 with the same number of connections, within the 5 % that runs of one program vary by.
      scenario.targets = [BenchTarget("shareOfAria2", .atLeast, 95, unit: "%", source: "at least as fast as aria2")]
    case .webNetworkChange:
      let size = (full ? 512 : 128) * mib
      scenario = Scenario(name: name, variant: "", role: .web, settle: settle, timeout: full ? 600 : 300)
      variant.append("8 connections")
      scenario.web = WebScenario(size: size, seed: 13, connections: 8, rate: 8 << 20, changeAt: 0.4)
      scenario.space = size
      scenario.targets = [BenchTarget("networkChangeCost", .atMost, 2, unit: "s", source: "a change of network costs less than two seconds")]
    }
    if [.download, .cloud, .seed].contains(scenario.role), let line = options.line {
      scenario.line = line
      variant.append("line \(line.name)")
    }
    if options.viaTracker, !scenario.peers.isEmpty {
      scenario.viaTracker = true
      variant.append("tracker")
    }
    scenario.variant = variant.joined(separator: ", ")
    return scenario
  }

  /// Slow seeds, some with everything and most with a part, each with its own speed and distance, the same every time.
  static func slowPeers(_ count: Int) -> [PeerProfile] {
    var generator = SeededGenerator(seed: 200)
    return (0..<count).map { index in
      PeerProfile(
        role: .seed, rate: Int.random(in: 32_768...98_304, using: &generator), latencyMs: Int.random(in: 40...250, using: &generator),
        have: index < count * 3 / 10 ? 1 : Double.random(in: 0.5...0.95, using: &generator), encryption: index % 2 == 0)
    }
  }

  /// Files of 1 to 64 KB in a hundred folders.
  static func smallFiles(_ count: Int) -> FixtureSpec {
    var generator = SeededGenerator(seed: 10_000)
    let files = (0..<count).map { index in
      FixtureSpec.File(
        path: [String(format: "Folder %02ld", index % 100), String(format: "File %05ld.dat", index + 1)],
        length: Int64.random(in: 1_024...65_536, using: &generator))
    }
    let total = files.reduce(Int64(0)) { $0 + $1.length }
    return FixtureSpec(name: "Small files", files: files, pieceLength: TorrentCreator.recommendedPieceLength(totalSize: total), seed: 7)
  }

  /// One of the idle seeds: 16 MB of zeros in 16 KB pieces, which takes no room on the disk. Names and sizes differ, so
  /// every one has its own info hash.
  public static func idleSeed(_ index: Int) -> FixtureSpec {
    .single(
      String(format: "Idle seed %04ld.bin", index + 1), length: Int64(16 << 20) + Int64(index % 64) * 16_384, pieceLength: 16_384, content: .zeros,
      seed: 8)
  }
}
