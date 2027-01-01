import Foundation
import OSLog
import ServerCore
import SwirlBridge

/// A person's space (`space` in their `[[users]]`): what their folders take is measured now and then, and when it's full their
/// unfinished downloads are paused and new ones refused, until there's room again. Seeding goes on, since it takes no space.
@MainActor
final class SpaceWatch {
  private(set) var rule: SpaceRule
  private(set) var used: Int64 = 0
  private let folders: [String]
  private let relay: EventRelay
  private var task: Task<Void, Never>?
  /// What was paused for space, to go on with once there's room: torrents, web downloads, and video and audio.
  private var paused: [String: Set<String>] = [:]
  private let log = Logger(subsystem: "Swirl", category: "Space")

  /// What only begins a download that takes space here, rather than in the cloud.
  static let adds: Set<String> = ["torrent.add", "torrent.addMagnet", "feed.download", "web.add", "web.addMetalink", "web.addPage", "media.add"]

  init(limit: Int64, folders: [String], relay: EventRelay) {
    rule = SpaceRule(limit: limit)
    self.folders = folders
    self.relay = relay
  }

  func start() {
    task = Task { @MainActor [self, folders] in
      let clock = ContinuousClock()
      while !Task.isCancelled {
        let began = clock.now
        // Reading the folders takes a while, and not on the main actor.
        let measured = await Task.detached(priority: .utility) { FolderSpace.measure(folders) }.value
        let took = began.duration(to: clock.now)
        used = measured.bytes
        if let change = rule.update(used: measured.bytes) { await changed(change) }
        let seconds = Double(took.components.seconds) + Double(took.components.attoseconds) / 1e18
        try? await Task.sleep(for: .seconds(spaceInterval(lastMeasureTook: seconds)))
      }
    }
  }

  func stop() { task?.cancel() }

  /// The answer to a call that would begin a download while the space is full, or one that wouldn't fit.
  func refusal(_ method: String, _ arguments: Data, sizes: [String: Int64]) -> Data? {
    guard Self.adds.contains(method) else { return nil }
    let object = (try? JSONSerialization.jsonObject(with: arguments)) as? [String: Any] ?? [:]
    // A download to the cloud only keeps pieces here for a while.
    if let save = object["save"] as? [String: Any], save["cloud"] != nil { return nil }
    let size = (object["token"] as? String).flatMap { sizes[$0] }
    guard !rule.allows(adding: method == "torrent.add" ? size : nil, used: used) else { return nil }
    let message =
      rule.isFull || size == nil ? EngineHost.SpaceWords.refused : EngineHost.SpaceWords.doesNotFit(left: Self.shown(max(rule.limit - used, 0)))
    let answer: [String: Any] = ["error": ["message": message, "code": "spaceFull"]]
    return (try? JSONSerialization.data(withJSONObject: answer)) ?? Data()
  }

  private func changed(_ change: SpaceRule.Change) async {
    switch change {
    case .full:
      var torrents: Set<String> = [], web: Set<String> = [], media: Set<String> = []
      for item in relay.latest("update")?["torrents"] as? [Any] ?? [] {
        guard let item = item as? [String: Any], let id = item["id"] as? String, !Self.flag(item["isComplete"]) else { continue }
        if !["paused", "stopped", "error"].contains(item["activity"] as? String ?? "") { torrents.insert(id) }
      }
      for item in relay.latest("web")?["downloads"] as? [Any] ?? [] {
        guard let item = item as? [String: Any], let id = item["id"] as? String else { continue }
        if ["queued", "connecting", "downloading"].contains(item["state"] as? String ?? "") { web.insert(id) }
      }
      for item in relay.latest("media")?["items"] as? [Any] ?? [] {
        guard let item = item as? [String: Any], let id = item["id"] as? String else { continue }
        if ["waiting", "downloading"].contains(item["state"] as? String ?? "") { media.insert(id) }
      }
      if !torrents.isEmpty { _ = await call("torrent.pause", ["ids": Array(torrents)]) }
      for id in web { _ = await call("web.pause", ["id": id]) }
      for id in media { _ = await call("media.pause", ["id": id]) }
      paused = ["torrent": torrents, "web": web, "media": media]
      log.notice("Space is full: \(torrents.count + web.count + media.count, privacy: .public) downloads wait")
      let message = EngineHost.SpaceWords.paused(at: Self.shown(used), of: Self.shown(rule.limit))
      relay.announce("problem", ["title": EngineHost.SpaceWords.fullTitle, "message": message])
    case .free:
      let torrents = paused["torrent"] ?? [], web = paused["web"] ?? [], media = paused["media"] ?? []
      paused = [:]
      if !torrents.isEmpty { _ = await call("torrent.resume", ["ids": Array(torrents)]) }
      for id in web { _ = await call("web.resume", ["id": id]) }
      for id in media { _ = await call("media.resume", ["id": id]) }
      log.notice("Space is free again: \(torrents.count + web.count + media.count, privacy: .public) downloads go on")
    }
  }

  private func call(_ method: String, _ arguments: [String: Any]) async -> Data {
    await EngineHost.call(method, arguments: (try? JSONSerialization.data(withJSONObject: arguments)) ?? Data("{}".utf8))
  }

  static func flag(_ value: Any?) -> Bool { (value as? Bool) ?? (value as? NSNumber)?.boolValue ?? false }

  static func shown(_ bytes: Int64) -> String {
    let units = ["B", "KB", "MB", "GB", "TB", "PB"]
    var value = Double(bytes), unit = 0
    while value >= 1000, unit < units.count - 1 {
      value /= 1000
      unit += 1
    }
    return unit == 0 ? "\(bytes) B" : "\(String(format: "%.1f", value)) \(units[unit])"
  }
}

/// Tells the engine when memory gets short, as Android's app does with `onTrimMemory`: from the service's own limit and from
/// how long processes waited for memory (`MemoryPressureRule`), every five seconds.
@MainActor
enum PressureWatch {
  private static var task: Task<Void, Never>?
  private static let log = Logger(subsystem: "Swirl", category: "Memory")

  static func start() {
    task = Task { @MainActor in
      var rule = MemoryPressureRule()
      let clock = ContinuousClock(), began = clock.now
      let folder = (try? String(contentsOfFile: "/proc/self/cgroup", encoding: .utf8)).flatMap(MemoryPressureRule.cgroupFolder)
      while !Task.isCancelled {
        let reading = await Task.detached(priority: .utility) { read(folder) }.value
        let elapsed = began.duration(to: clock.now).components.seconds
        if let level = rule.update(used: reading.used, limit: reading.limit, some: reading.some, full: reading.full, now: Double(elapsed)) {
          let arguments = (try? JSONSerialization.data(withJSONObject: ["level": level.rawValue])) ?? Data("{}".utf8)
          _ = await EngineHost.call("app.memoryPressure", arguments: arguments)
          log.notice("Memory pressure: \(level.rawValue, privacy: .public)")
        }
        try? await Task.sleep(for: .seconds(5))
      }
    }
  }

  static func stop() { task?.cancel() }

  private nonisolated static func read(_ folder: String?) -> (used: Int?, limit: Int?, some: Double?, full: Double?) {
    func text(_ path: String) -> String? { try? String(contentsOfFile: path, encoding: .utf8) }
    func number(_ path: String) -> Int? { text(path).flatMap { Int($0.trimmingCharacters(in: .whitespacesAndNewlines)) } }
    var used: Int?, limit: Int?
    var pressure = text("/proc/pressure/memory")
    if let folder {
      used = number(folder + "/memory.current")
      // "max" is no limit, which `number` leaves out.
      limit = number(folder + "/memory.max")
      pressure = text(folder + "/memory.pressure") ?? pressure
    }
    let averages: (some: Double?, full: Double?) = pressure.map(MemoryPressureRule.averages) ?? (nil, nil)
    return (used, limit, averages.some, averages.full)
  }
}
