import Foundation

/// A report about Swirl's state that the person makes and shares themselves, to get help with a problem. The apps
/// show all of it before anything is shared, and nothing ever sends it by itself. It's in English, so that whoever helps
/// can read it, and it never has a name, an address, a link or a path: transfers are only counted, settings and the
/// network only show their numbers, switches and choices (`DiagnosticsRedaction`), and errors only their kind (`ProblemLog`).
public struct DiagnosticsReport: Sendable, Hashable {
  public struct Section: Sendable, Hashable {
    public var title: String
    public var lines: [String]

    public init(_ title: String, _ lines: [String]) {
      self.title = title
      self.lines = lines
    }
  }

  public var sections: [Section]

  public init(sections: [Section]) { self.sections = sections }

  /// The whole report, which is what's shown and what's shared.
  public var text: String {
    sections.map { section in ([section.title] + section.lines.map { "  " + $0 }).joined(separator: "\n") }.joined(separator: "\n\n") + "\n"
  }
}

extension TorrentSession {
  /// What the engine says about itself for the diagnostics report: the memory budget and what the process holds, how many
  /// transfers do what and why they wait, the network and the route, the settings, and the kinds of recent errors.
  public func diagnostics(now: Date = Date()) async -> [DiagnosticsReport.Section] {
    var snapshots: [TorrentSnapshot] = []
    for id in order {
      if let controller = controllers[id] { snapshots.append(await controller.snapshot()) }
    }
    return [
      DiagnosticsReport.Section("Memory", Self.memoryLines(await memoryUsage()) + ProcessResources.current().lines),
      DiagnosticsReport.Section("Transfers", Self.transferLines(snapshots)),
      DiagnosticsReport.Section("Network", networkLines(lastPublished?.statistics ?? statistics)),
      DiagnosticsReport.Section("Settings", DiagnosticsRedaction.lines(of: configuration)),
      DiagnosticsReport.Section("Recent problems", ProblemLog.lines(now: now)),
    ]
  }

  /// The budget's totals. Who holds what is only counted, because some accounts are named after what they're for.
  static func memoryLines(_ report: MemoryReport) -> [String] {
    func size(_ bytes: Int) -> String { String(format: "%.1f MB", Double(bytes) / 1_048_576) }
    var lines = [
      "Budget: \(size(report.reserved)) of \(size(report.limit)), at most \(size(report.ceiling)) (\(report.deviceClass.rawValue)), peak \(size(report.peak))",
      "Promised \(size(report.promised)), waiting \(report.waiting), pressure \(report.pressure.name)",
    ]
    let uses = MemoryUse.allCases.compactMap { use in report.byUse[use].flatMap { $0 > 0 ? "\(use.rawValue) \(size($0))" : nil } }
    if !uses.isEmpty { lines.append("By use: " + uses.joined(separator: ", ")) }
    let transfers = report.holders.filter(\.isTransfer).count
    lines.append("Accounts: \(transfers) transfers, \(report.holders.count - transfers) others")
    return lines
  }

  static func transferLines(_ snapshots: [TorrentSnapshot]) -> [String] {
    func counted(_ names: [String]) -> String {
      Dictionary(grouping: names, by: { $0 }).map { ($0.key, $0.value.count) }.sorted { $0.0 < $1.0 }.map { "\($0.0) \($0.1)" }.joined(separator: ", ")
    }
    var lines = ["In all: \(snapshots.count)"]
    if !snapshots.isEmpty { lines.append("By state: " + counted(snapshots.map(\.activity.rawValue))) }
    let reasons = snapshots.compactMap { $0.waitReason?.kind }
    if !reasons.isEmpty { lines.append("Waiting because: " + counted(reasons)) }
    lines.append(
      "With a problem \(snapshots.filter { $0.errorMessage != nil }.count), stalled \(snapshots.filter(\.isStalled).count), "
        + "checking \(snapshots.filter { $0.checkProgress != nil }.count), to the cloud \(snapshots.filter { $0.destination != nil }.count), "
        + "private \(snapshots.filter(\.isPrivate).count), in order \(snapshots.filter(\.isSequential).count)")
    return lines
  }

  func networkLines(_ stats: SessionStatistics) -> [String] {
    var lines = [
      "Network available: \(networkAvailable.withLock { $0 }), route ready: \(network.routeIsReady.withLock { $0 })",
      "Listening: \(stats.isListening), port \(stats.listenPort), connected peers \(stats.connectedPeers)",
      "DHT nodes: \(stats.dhtNodes) (IPv4 \(stats.dhtNodesIPv4), IPv6 \(stats.dhtNodesIPv6)), only asks: \(stats.dhtReadOnly)",
      "Alternative speeds: \(stats.alternativeSpeedsActive), time plan: \(stats.isScheduleActive)",
    ]
    if let waiting = stats.waiting { lines.append("Everything waits because: \(waiting.kind)") }
    lines += DiagnosticsRedaction.lines(of: stats.route, prefix: "route")
    lines += DiagnosticsRedaction.lines(of: stats.portMapping, prefix: "portMapping")
    lines += DiagnosticsRedaction.lines(of: stats.utp, prefix: "utp")
    lines += DiagnosticsRedaction.lines(of: stats.holepunch, prefix: "holepunch")
    lines += DiagnosticsRedaction.lines(of: stats.reachability, prefix: "reachability")
    lines += DiagnosticsRedaction.lines(of: stats.blocklist, prefix: "blocklist")
    if let speed = stats.uploadSpeed { lines += DiagnosticsRedaction.lines(of: speed, prefix: "uploadSpeed") }
    if let mobile = stats.mobileData { lines += DiagnosticsRedaction.lines(of: mobile, prefix: "mobileData") }
    return lines
  }
}

/// Turns any value into lines with only its numbers, switches and choices, by its own structure (`Mirror`), so that what
/// it gets later is safe too. Text of any kind, links, data, dates and identifiers are left out, collections are only
/// counted, because their keys and items can be names, and whatever is named like an address or a secret is left out with
/// all it holds, also when it's a number.
public enum DiagnosticsRedaction {
  static let hiddenWords = [
    "address", "host", "external", "outside", "gateway", "ssid", "password", "secret", "token", "cookie", "login", "user", "account", "email",
    "name", "path", "url", "link", "folder", "directory",
  ]
  static let lineLimit = 400

  public static func lines(of value: Any, prefix: String = "") -> [String] {
    var lines: [String] = []
    walk(value, prefix, depth: 0, into: &lines)
    return lines
  }

  private static func walk(_ value: Any, _ label: String, depth: Int, into lines: inout [String]) {
    guard lines.count < lineLimit, depth <= 8 else { return }
    let last = label.split(separator: ".").last.map { $0.lowercased() } ?? ""
    if hiddenWords.contains(where: { last.contains($0) }) { return }
    let shown = label.isEmpty ? "value" : label
    if let leaf = leaf(value) { return lines.append("\(shown): \(leaf)") }
    if isLeftOut(value) { return }
    let mirror = Mirror(reflecting: value)
    switch mirror.displayStyle {
    case .optional:
      if let child = mirror.children.first { walk(child.value, label, depth: depth, into: &lines) }
    case .collection, .set, .dictionary:
      lines.append("\(shown): \(mirror.children.count) items")
    case .enum:
      guard let child = mirror.children.first else { return lines.append("\(shown): \(String(describing: value))") }
      let choice = child.label ?? "case"
      lines.append("\(shown): \(choice)")
      walk(child.value, label.isEmpty ? choice : label + "." + choice, depth: depth + 1, into: &lines)
    case .struct, .class, .tuple:
      for (index, child) in mirror.children.enumerated() {
        let name = child.label ?? String(index)
        walk(child.value, label.isEmpty ? name : label + "." + name, depth: depth + 1, into: &lines)
      }
    default:
      return
    }
  }

  private static func leaf(_ value: Any) -> String? {
    if let value = value as? Bool { return value ? "yes" : "no" }
    if let value = value as? any BinaryInteger { return "\(value)" }
    if let value = value as? Double { return value.isFinite ? String(format: "%g", value) : "\(value)" }
    if let value = value as? Float { return value.isFinite ? String(format: "%g", Double(value)) : "\(value)" }
    if let value = value as? Duration { return "\(value)" }
    return nil
  }

  private static func isLeftOut(_ value: Any) -> Bool {
    value is String || value is Substring || value is Character || value is URL || value is Data || value is Date || value is UUID
      || value is ContinuousClock.Instant
  }
}
