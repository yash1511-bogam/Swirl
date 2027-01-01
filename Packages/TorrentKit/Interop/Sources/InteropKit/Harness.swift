import Foundation
import TorrentCore

public struct RunOptions: Sendable {
  public var set: TestSet
  public var clients: [ClientKind]
  /// Only cells whose identifier contains this.
  public var filter: String?
  public var placement: Placement
  public var sandbox: Bool
  /// Keeps the data of cells that passed, too.
  public var keepWork: Bool
  /// The `swirl-node` program, for the host placement.
  public var nodeExecutable: URL
  /// The image with `swirl-node`, for the network placement.
  public var swirlImage: String
  /// Packages/TorrentKit/Interop.
  public var root: URL

  public init(
    set: TestSet, clients: [ClientKind], filter: String?, placement: Placement, sandbox: Bool, keepWork: Bool, nodeExecutable: URL,
    swirlImage: String, root: URL
  ) {
    self.set = set
    self.clients = clients
    self.filter = filter
    self.placement = placement
    self.sandbox = sandbox
    self.keepWork = keepWork
    self.nodeExecutable = nodeExecutable
    self.swirlImage = swirlImage
    self.root = root
  }

  public var build: URL { root.appending(path: "build") }
  public var work: URL { build.appending(path: "work") }
  public var content: URL { build.appending(path: "content") }
  public var composeFile: URL { root.appending(path: "Network/compose.yaml") }
}

/// Runs the cells, a lane for each client, and collects what happened.
public struct Harness: Sendable {
  public let options: RunOptions
  public let docker: Docker
  public let gateway: Gateway
  let store: ContentStore
  let log: @Sendable (String) -> Void

  public init(options: RunOptions, log: @escaping @Sendable (String) -> Void) {
    self.options = options
    docker = Docker(composeFile: options.composeFile, workFolder: options.work, contentFolder: options.content)
    gateway = Gateway()
    store = ContentStore(root: options.content)
    self.log = log
  }

  public func endpoint(_ kind: ClientKind) -> ClientEndpoint {
    let address = Addresses.client(kind)
    return ClientEndpoint(
      kind: kind, apiHost: "127.0.0.1", apiPort: address.doorAPIPort, addressV4: address.v4, addressV6: address.v6, peerPort: Addresses.peerPort)
  }

  /// The interface of a client's copy behind the second router, which the gateway reaches on the home network.
  public func homeEndpoint(_ kind: ClientKind, _ home: Addresses.Client) -> ClientEndpoint {
    ClientEndpoint(kind: kind, apiHost: "127.0.0.1", apiPort: home.doorAPIPort, addressV4: home.v4, addressV6: home.v6, peerPort: Addresses.peerPort)
  }

  public func cells() -> [Cell] {
    Matrix.cells(options.set, clients: options.clients).filter { cell in options.filter.map { cell.id.contains($0) } ?? true }
  }

  public func run() async throws -> RunResult {
    let started = Date()
    var warnings: [String] = []
    try await gateway.waitUntilReady(timeout: .seconds(120))
    try await gateway.reset()
    if let warning = try await docker.proveIsolation() { warnings.append(warning) }
    let chosen = cells()
    // Every dataset is made before the lanes start, so that two never make the same one at once.
    var manifests: [Dataset: Manifest] = [:]
    for dataset in Set(chosen.filter { Capabilities.skip($0, placement: options.placement) == nil }.map(Dataset.suiting)) {
      log("Preparing \(dataset.folder)")
      manifests[dataset] = try store.prepare(dataset)
    }
    var versions: [String: String] = [:]
    for client in options.clients {
      let driver = Clients.driver(for: endpoint(client))
      try await driver.waitUntilReady(timeout: .seconds(240))
      versions[client.rawValue] = (try? await driver.version()) ?? "?"
      log("\(client.displayName): \(versions[client.rawValue] ?? "?")")
    }
    // The copies behind the second router, for the holepunching cells that run.
    for client in options.clients {
      guard let home = Addresses.home(client),
        chosen.contains(where: { $0.client == client && $0.discovery == .holepunch && Capabilities.skip($0, placement: options.placement) == nil })
      else { continue }
      let driver = Clients.driver(for: homeEndpoint(client, home))
      try await driver.waitUntilReady(timeout: .seconds(240))
      let name = Addresses.homeService(client)
      versions[name] = (try? await driver.version()) ?? "?"
      log("\(client.displayName) behind the second router (\(name)): \(versions[name] ?? "?")")
    }
    let creator = QBittorrent(endpoint: endpoint(.qbittorrent), http: HTTPClient(timeout: 60))
    try await creator.waitUntilReady(timeout: .seconds(240))
    let helper = QBittorrent(
      endpoint: ClientEndpoint(
        kind: .qbittorrent, apiHost: "127.0.0.1", apiPort: Addresses.helper.doorAPIPort, addressV4: Addresses.helper.v4,
        addressV6: Addresses.helper.v6, peerPort: Addresses.peerPort),
      http: HTTPClient())
    try await helper.waitUntilReady(timeout: .seconds(240))
    try await helper.removeAll()
    // uTP too: for holepunching, Swirl reaches it by uTP alone, and it tells the other side that Swirl speaks uTP.
    try await helper.apply(ClientSettings(encryption: .preferred, dht: false, pex: true, lpd: false, utp: true))
    try await helper.setLimits(download: 2_048, upload: 2_048)
    let manifestsByDataset = manifests
    let sandboxUsed = Locked(false)
    let results = await withTaskGroup(of: [CellResult].self) { group in
      for client in options.clients {
        let mine = chosen.filter { $0.client == client }
        guard !mine.isEmpty else { continue }
        group.addTask {
          var finished: [CellResult] = []
          let lane = Lane(
            harness: self, kind: client, number: Addresses.lane(client), driver: Clients.driver(for: endpoint(client)), creator: creator,
            helper: helper, manifests: manifestsByDataset, sandboxUsed: sandboxUsed)
          for cell in mine {
            let result = await lane.run(cell)
            log("\(result.verdict.rawValue.padding(toLength: 7, withPad: " ", startingAt: 0)) \(cell.id)\(result.reason.map { ": \($0)" } ?? "")")
            finished.append(result)
          }
          return finished
        }
      }
      var all: [CellResult] = []
      for await batch in group { all += batch }
      return all
    }
    let order = Dictionary(uniqueKeysWithValues: chosen.enumerated().map { ($0.element.id, $0.offset) })
    let images = (try? await docker.images()) ?? [:]
    return RunResult(
      started: started, finished: Date(), set: options.set, placement: options.placement, swirl: await Self.swirlVersion(root: options.root),
      sandboxed: sandboxUsed.value, versions: versions, images: images, warnings: warnings,
      cells: results.sorted { (order[$0.id] ?? 0) < (order[$1.id] ?? 0) })
  }

  static func swirlVersion(root: URL) async -> String {
    let commit = (try? await Command.check(["git", "rev-parse", "--short=12", "HEAD"], in: root, timeout: .seconds(20)))?
      .trimmingCharacters(in: .whitespacesAndNewlines)
    let changes = (try? await Command.check(["git", "status", "--porcelain", "--", "../"], in: root, timeout: .seconds(20))) ?? ""
    return (commit ?? "unknown") + (changes.isEmpty ? "" : " with changes")
  }
}

/// A small value that several lanes write.
final class Locked<Value: Sendable>: @unchecked Sendable {
  private let lock = NSLock()
  private var stored: Value
  init(_ value: Value) { stored = value }
  var value: Value {
    get { lock.withLock { stored } }
    set { lock.withLock { stored = newValue } }
  }
}
