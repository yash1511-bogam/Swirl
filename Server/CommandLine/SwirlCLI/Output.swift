import Foundation
import RemoteKit
import ServerCore

/// How values read for people: sizes and speeds in decimal units as the apps show them, times in hours and minutes.
public enum Format {
  public static func bytes(_ value: Int64) -> String {
    let units = ["B", "kB", "MB", "GB", "TB", "PB"]
    var number = Double(max(value, 0))
    var unit = 0
    while number >= 1000, unit < units.count - 1 {
      number /= 1000
      unit += 1
    }
    return unit == 0 ? "\(Int(number)) B" : String(format: number < 10 ? "%.1f" : "%.0f", number) + " " + units[unit]
  }

  public static func rate(_ bytesPerSecond: Int64) -> String { bytesPerSecond <= 0 ? "–" : bytes(bytesPerSecond) + "/s" }

  public static func percent(_ progress: Double) -> String {
    let value = min(max(progress, 0), 1) * 100
    return value > 99.9 && value < 100 ? "99.9%" : String(format: value < 10 && value > 0 ? "%.1f%%" : "%.0f%%", value)
  }

  public static func duration(_ seconds: Double?) -> String {
    guard let seconds, seconds.isFinite, seconds >= 0 else { return "–" }
    let whole = Int(seconds)
    if whole < 60 { return "\(whole)s" }
    if whole < 3600 { return "\(whole / 60)m" }
    if whole < 86_400 { return "\(whole / 3600)h \(whole % 3600 / 60)m" }
    return "\(whole / 86_400)d \(whole % 86_400 / 3600)h"
  }

  /// The first eight digits of a transfer's hash, which `pause`, `resume` and the others take.
  public static func short(_ transfer: [String: JSONValue]) -> String { String(hash(transfer).prefix(8)) }

  static func hash(_ transfer: [String: JSONValue]) -> String {
    (transfer["infoHashV1"]?.stringValue ?? transfer["infoHashV2"]?.stringValue ?? transfer["id"]?.stringValue ?? "").lowercased()
  }

  /// A transfer's activity in a few words.
  public static func state(_ transfer: [String: JSONValue]) -> String {
    let words: [String: String] = [
      "checking": "Checking", "fetchingMetadata": "Getting info", "downloading": "Downloading", "seeding": "Seeding", "paused": "Paused",
      "stopped": "Stopped", "queuedForDownload": "Queued", "queuedForSeeding": "Queued to seed", "error": "Error",
    ]
    let activity = transfer["activity"]?.stringValue ?? "stopped"
    if activity == "downloading", transfer["isStalled"]?.boolValue == true { return "Stalled" }
    return words[activity] ?? TerminalText.clean(activity)
  }

  /// Rows under a head, each column as wide as its widest cell, and the last one cut to what's left of the line. The cells are
  /// mostly names from elsewhere, which lose what a terminal would follow (TerminalText).
  public static func table(_ head: [String], _ rows: [[String]], width: Int = 120) -> String {
    guard !head.isEmpty else { return "" }
    let rows = rows.map { $0.map(TerminalText.clean) }
    var widths = head.map(\.count)
    for row in rows {
      for (index, cell) in row.enumerated() where index < widths.count { widths[index] = max(widths[index], cell.count) }
    }
    let fixed = widths.dropLast().reduce(0) { $0 + $1 + 2 }
    widths[widths.count - 1] = max(min(widths[widths.count - 1], width - fixed), 12)
    func line(_ cells: [String]) -> String {
      cells.enumerated().map { index, cell in
        let column = widths[min(index, widths.count - 1)]
        if index == cells.count - 1 { return cell.count > column ? String(cell.prefix(max(column - 1, 1))) + "…" : cell }
        return cell.padding(toLength: column, withPad: " ", startingAt: 0)
      }.joined(separator: "  ")
    }
    return ([line(head)] + rows.map(line)).joined(separator: "\n")
  }

  /// A setting's value as `settings` shows it.
  public static func value(_ value: JSONValue) -> String {
    if case .string(let text) = value { return TerminalText.clean(text) }
    return TerminalText.json(String(decoding: value.serialized, as: UTF8.self))
  }
}

/// What `settings set name=value` sends: true, false, a number, JSON, or else the text as it is.
public enum SettingValue {
  public static func parse(_ text: String) -> JSONValue {
    switch text {
    case "true": return true
    case "false": return false
    default:
      if let whole = Int64(text) { return .integer(whole) }
      if let number = Double(text), number.isFinite { return JSONValue(number) }
      if let first = text.first, first == "{" || first == "[" || first == "\"", let value = try? JSONValue(parsing: Data(text.utf8)) { return value }
      return .string(text)
    }
  }
}

/// What the commands show, made from the server's answers alone, so that tests can check them without a server.
public enum Render {
  /// The transfers of an `update` state, filtered and in order, as rows and as JSON.
  public static func transfers(
    _ update: JSONValue, filter: String?, category: String?, label: String?, sort: String?, categories: [String: String]
  ) -> [[String: JSONValue]] {
    var transfers = (update["torrents"]?.arrayValue ?? []).compactMap(\.objectValue)
    if let filter, filter != "all" {
      transfers = transfers.filter { transfer in
        let activity = transfer["activity"]?.stringValue ?? ""
        switch filter {
        case "downloading": return ["downloading", "fetchingMetadata"].contains(activity)
        case "seeding": return activity == "seeding"
        case "paused": return activity == "paused" || activity == "stopped"
        case "active": return (transfer["downloadRate"]?.doubleValue ?? 0) > 0 || (transfer["uploadRate"]?.doubleValue ?? 0) > 0
        case "error": return activity == "error"
        case "complete": return transfer["isComplete"]?.boolValue == true
        case "queued": return activity.hasPrefix("queued")
        case "checking": return activity == "checking"
        default: return true
        }
      }
    }
    if let category {
      transfers = transfers.filter { transfer in
        let name = transfer["category"]?.stringValue.flatMap { categories[$0] } ?? ""
        return name.lowercased() == category.lowercased()
      }
    }
    if let label { transfers = transfers.filter { ($0["labels"]?.arrayValue ?? []).contains(.string(label)) } }
    func number(_ transfer: [String: JSONValue], _ key: String) -> Double { transfer[key]?.doubleValue ?? 0 }
    switch sort ?? "queue" {
    case "name": transfers.sort { ($0["name"]?.stringValue ?? "").localizedStandardCompare($1["name"]?.stringValue ?? "") == .orderedAscending }
    case "added": transfers.sort { number($0, "addedDate") > number($1, "addedDate") }
    case "progress": transfers.sort { number($0, "progress") > number($1, "progress") }
    case "size": transfers.sort { number($0, "wantedSize") > number($1, "wantedSize") }
    case "down": transfers.sort { number($0, "downloadRate") > number($1, "downloadRate") }
    case "up": transfers.sort { number($0, "uploadRate") > number($1, "uploadRate") }
    case "ratio": transfers.sort { number($0, "ratio") > number($1, "ratio") }
    default: transfers.sort { number($0, "queuePosition") < number($1, "queuePosition") }
    }
    return transfers
  }

  public static func list(_ transfers: [[String: JSONValue]], width: Int) -> String {
    guard !transfers.isEmpty else { return "No transfers." }
    let rows = transfers.map { t -> [String] in
      [
        Format.short(t), Format.state(t), Format.percent(t["progress"]?.doubleValue ?? 0), Format.bytes(Int64(t["wantedSize"]?.doubleValue ?? 0)),
        Format.rate(Int64(t["downloadRate"]?.doubleValue ?? 0)), Format.rate(Int64(t["uploadRate"]?.doubleValue ?? 0)),
        String(format: "%.2f", t["ratio"]?.doubleValue ?? 0), t["name"]?.stringValue ?? "",
      ]
    }
    return Format.table(["ID", "State", "Done", "Size", "Down", "Up", "Ratio", "Name"], rows, width: width)
  }

  public static func details(_ details: JSONValue) -> String {
    let t = details["snapshot"]?.objectValue ?? [:]
    // What the torrent, its trackers and the engine said, without what a terminal would follow.
    func text(_ key: String) -> String { TerminalText.clean(t[key]?.stringValue ?? "") }
    var lines = [
      text("name"), "",
      "Hash:        \(TerminalText.clean(Format.hash(t)))",
      "State:       \(Format.state(t))\(t["errorMessage"]?.stringValue.map { " – \(TerminalText.clean($0))" } ?? "")",
      "Done:        \(Format.percent(t["progress"]?.doubleValue ?? 0)) of \(Format.bytes(Int64(t["wantedSize"]?.doubleValue ?? 0)))",
      "Speed:       ↓ \(Format.rate(Int64(t["downloadRate"]?.doubleValue ?? 0)))  ↑ \(Format.rate(Int64(t["uploadRate"]?.doubleValue ?? 0)))",
      "Time left:   \(Format.duration(t["eta"]?.doubleValue))",
      "Peers:       \(t["connectedSeeds"]?.intValue ?? 0) seeds, \(t["connectedPeers"]?.intValue ?? 0) peers",
      "Uploaded:    \(Format.bytes(Int64(t["uploadedTotal"]?.doubleValue ?? 0))), ratio \(String(format: "%.2f", t["ratio"]?.doubleValue ?? 0))",
      "Folder:      \(text("savePath"))",
    ]
    if let labels = t["labels"]?.arrayValue?.compactMap(\.stringValue), !labels.isEmpty {
      lines.append("Labels:      \(TerminalText.clean(labels.joined(separator: ", ")))")
    }
    if t["isPrivate"]?.boolValue == true { lines.append("Private:     only its own trackers") }
    let files = (details["files"]?.arrayValue ?? []).compactMap(\.objectValue)
    if !files.isEmpty {
      lines += ["", "Files"]
      let rows = files.prefix(500).map { file -> [String] in
        let priority = file["priority"]?.intValue ?? 4
        let words = [0: "Skip", 1: "Low", 4: "Normal", 6: "High", 7: "Highest"]
        return [
          String(file["index"]?.intValue ?? 0), Format.percent(file["progress"]?.doubleValue ?? 0), Format.bytes(Int64(file["length"]?.doubleValue ?? 0)),
          words[priority] ?? String(priority), (file["path"]?.arrayValue ?? []).compactMap(\.stringValue).joined(separator: "/"),
        ]
      }
      lines.append(Format.table(["#", "Done", "Size", "Priority", "Path"], rows))
      if files.count > 500 { lines.append("… and \(files.count - 500) more (--json has all of them)") }
    }
    let trackers = (details["trackers"]?.arrayValue ?? []).compactMap(\.objectValue)
    if !trackers.isEmpty {
      lines += ["", "Trackers"]
      let rows = trackers.map { tracker -> [String] in
        [
          String(tracker["tier"]?.intValue ?? 0), tracker["state"]?.stringValue ?? "", tracker["seeders"]?.intValue.map(String.init) ?? "–",
          tracker["leechers"]?.intValue.map(String.init) ?? "–", tracker["url"]?.stringValue ?? "",
        ]
      }
      lines.append(Format.table(["Tier", "State", "Seeds", "Peers", "Address"], rows))
    }
    return lines.joined(separator: "\n")
  }

  public static func status(_ status: JSONValue, statistics: JSONValue?, transfers: Int) -> String {
    var lines: [String] = []
    if let name = status["name"]?.stringValue { lines.append(TerminalText.clean(name)) }
    let inner = status["status"] ?? status
    if let version = inner["version"]?.stringValue { lines.append("Version:     \(TerminalText.clean(version))") }
    if let uptime = inner["uptime"]?.doubleValue { lines.append("Running for: \(Format.duration(uptime))") }
    if let health = status["health"]?.stringValue { lines.append("Health:      \(TerminalText.clean(health))") }
    if let users = inner["users"]?.intValue, let running = inner["running"]?.intValue { lines.append("Engines:     \(running) of \(users) run") }
    if let rights = status["rights"]?.stringValue { lines.append("This device: may \(TerminalText.clean(rights))") }
    if let statistics {
      lines.append("Speed:       ↓ \(Format.rate(Int64(statistics["downloadRate"]?.doubleValue ?? 0)))  ↑ \(Format.rate(Int64(statistics["uploadRate"]?.doubleValue ?? 0)))")
      lines.append("Peers:       \(statistics["connectedPeers"]?.intValue ?? 0), port \(statistics["listenPort"]?.intValue ?? 0)\(statistics["isListening"]?.boolValue == false ? " (not listening)" : "")")
      if statistics["alternativeSpeedsActive"]?.boolValue == true { lines.append("Alternative speed limits are on.") }
    }
    lines.append("Transfers:   \(transfers)")
    return lines.joined(separator: "\n")
  }

  /// The speed limits of `settings`, in KiB/s.
  public static func speed(_ settings: JSONValue) -> String {
    func limit(_ enabled: String?, _ key: String) -> String {
      let isOn = enabled.map { settings[$0]?.boolValue == true } ?? true
      let value = settings[key]?.intValue ?? 0
      return isOn && value > 0 ? "\(value) KiB/s" : "none"
    }
    return [
      "Download:              \(limit("downloadLimitEnabled", "downloadLimit"))",
      "Upload:                \(limit("uploadLimitEnabled", "uploadLimit"))",
      "Alternative download:  \(limit(nil, "alternativeDownloadLimit"))",
      "Alternative upload:    \(limit(nil, "alternativeUploadLimit"))",
      "Alternative limits:    \(settings["alternativeSpeedsEnabled"]?.boolValue == true ? "on" : "off")",
    ].joined(separator: "\n")
  }

  /// Category IDs by their names, from `category.list`.
  public static func categoryNames(_ state: JSONValue) -> [String: String] {
    var names: [String: String] = [:]
    for category in (state["settings"]?["categories"]?.arrayValue ?? []).compactMap(\.objectValue) {
      if let id = category["id"]?.stringValue, let name = category["name"]?.stringValue { names[id] = name }
    }
    return names
  }

  public static func categories(_ state: JSONValue) -> String {
    let categories = (state["settings"]?["categories"]?.arrayValue ?? []).compactMap(\.objectValue)
    guard !categories.isEmpty else { return "No categories." }
    let rows = categories.map { category -> [String] in
      let id = category["id"]?.stringValue ?? ""
      let place = category["place"]?["folder"]?.stringValue ?? (category["place"]?["cloud"] != nil ? "(in the cloud)" : "")
      return [category["name"]?.stringValue ?? "", String(state["counts"]?[id]?.intValue ?? 0), place]
    }
    return Format.table(["Name", "Transfers", "Place"], rows)
  }

  public static func feeds(_ state: JSONValue) -> String {
    let feeds = (state["feeds"]?.arrayValue ?? []).compactMap(\.objectValue)
    guard !feeds.isEmpty else { return "No feeds." }
    let rows = feeds.map { feed -> [String] in
      let id = feed["id"]?.stringValue ?? ""
      let items = (state["items"]?[id]?.arrayValue ?? []).compactMap(\.objectValue)
      let unread = items.filter { $0["isRead"]?.boolValue != true }.count
      return [String(id.prefix(8)).lowercased(), "\(items.count)", "\(unread)", feed["problem"]?.stringValue ?? "", feed["title"]?.stringValue ?? feed["url"]?.stringValue ?? ""]
    }
    return Format.table(["ID", "Items", "New", "Problem", "Title"], rows)
  }

  public static func settings(_ settings: JSONValue, names: [String]) -> String {
    let all = settings.objectValue ?? [:]
    let chosen = names.isEmpty ? all.keys.sorted() : names
    return chosen.map { name in "\(TerminalText.clean(name)) = \(all[name].map(Format.value) ?? "(there's no such setting)")" }.joined(separator: "\n")
  }

  /// Paired devices, as remote control's socket or `remote.devices` lists them.
  public static func devices(_ devices: [JSONValue]) -> String {
    guard !devices.isEmpty else { return "No paired devices." }
    let rows = devices.compactMap(\.objectValue).map { device -> [String] in
      let lastUsed = device["lastUsed"]?.doubleValue.map { Date(timeIntervalSince1970: $0).formatted(date: .abbreviated, time: .shortened) } ?? ""
      return [
        String((device["id"]?.stringValue ?? "").prefix(8)).lowercased(), device["rights"]?.stringValue ?? "",
        device["isConnected"]?.boolValue == true ? "now" : lastUsed, "\(device["name"]?.stringValue ?? "") (\(device["system"]?.stringValue ?? ""))",
      ]
    }
    return Format.table(["ID", "Rights", "Last used", "Device"], rows)
  }
}

/// Which transfers the words of a command name: the start of a hash (six digits or more), a whole name, or all.
public enum Choose {
  public static func transfers(_ given: [String], in update: JSONValue) throws(Failure) -> [String] {
    let transfers = (update["torrents"]?.arrayValue ?? []).compactMap(\.objectValue)
    if given.count == 1, given[0].lowercased() == "all" { return transfers.compactMap { $0["id"]?.stringValue } }
    var ids: [String] = []
    for word in given {
      let lower = word.lowercased()
      var found = transfers.filter { ($0["name"]?.stringValue ?? "").lowercased() == lower }
      if found.isEmpty, lower.count >= 6, lower.allSatisfy(\.isHexDigit) {
        found = transfers.filter { transfer in
          [transfer["infoHashV1"], transfer["infoHashV2"], transfer["id"]].contains { $0?.stringValue?.lowercased().hasPrefix(lower) == true }
        }
      }
      guard !found.isEmpty else { throw .refused("There's no transfer \(word.prefix(60)). swirl list shows them, each with the start of its hash.") }
      guard found.count == 1, let id = found[0]["id"]?.stringValue else {
        throw .usage("\(word.prefix(60)) names \(found.count) transfers: give more of the hash.")
      }
      if !ids.contains(id) { ids.append(id) }
    }
    return ids
  }
}
