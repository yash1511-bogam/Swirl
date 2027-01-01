import Foundation

/// What one person's engine reports for monitoring: numbers, and names of kinds and states that Swirl itself made. Nothing
/// in it names a transfer, a file, a folder, a server, an address or a person, so it may be shown to anyone who monitors.
public struct EngineNumbers: Codable, Sendable, Equatable {
  public var downloadRate: Double = 0
  public var uploadRate: Double = 0
  /// Since the library was made.
  public var downloaded: Int64 = 0
  public var uploaded: Int64 = 0
  public var peers = 0
  /// Nodes the DHT knows, by "ipv4" and "ipv6".
  public var dhtNodes: [String: Int] = [:]
  public var isListening = false
  /// Transfers by kind ("torrent", "web", "media", "upload") and by state, such as "downloading".
  public var transfers: [String: [String: Int]] = [:]
  /// The memory budget: "limit", "ceiling", "reserved", "peak", "promised" and "waiting".
  public var memory: [String: Int] = [:]
  public var memoryByUse: [String: Int] = [:]
  public var pressure = "normal"
  /// The engine's process, in bytes of memory.
  public var resident = 0
  /// Errors by kind since the engine started: "torrent", "web", "media", "problem", "watchedFolder".
  public var errors: [String: Int] = [:]
  /// Calls that failed, by the bridge's code, such as "notFound".
  public var callErrors: [String: Int] = [:]
  public var spaceUsed: Int64?
  public var spaceLimit: Int64?
  public var isSpaceFull = false

  public init() {}

  /// At most this many kinds of errors are told apart. More are "other", so that nothing grows without end.
  static let distinctKinds = 32

  /// The numbers of an `update` event: speeds, totals, peers, DHT and transfers by state.
  public mutating func take(update: [String: Any]) {
    if let statistics = update["statistics"] as? [String: Any] {
      downloadRate = Self.double(statistics["downloadRate"]) ?? 0
      uploadRate = Self.double(statistics["uploadRate"]) ?? 0
      downloaded = Self.integer(statistics["allTimeDownloaded"]) ?? downloaded
      uploaded = Self.integer(statistics["allTimeUploaded"]) ?? uploaded
      peers = Self.integer(statistics["connectedPeers"]).map { Int($0) } ?? 0
      dhtNodes = ["ipv4": Self.integer(statistics["dhtNodesIPv4"]).map { Int($0) } ?? 0, "ipv6": Self.integer(statistics["dhtNodesIPv6"]).map { Int($0) } ?? 0]
      isListening = (statistics["isListening"] as? Bool) ?? Self.integer(statistics["isListening"]).map { $0 != 0 } ?? false
    }
    transfers["torrent"] = Self.states(update["torrents"], key: "activity")
  }

  /// `web`'s downloads, `media`'s and `uploads`' items, by state.
  public mutating func take(web: [String: Any]) { transfers["web"] = Self.states(web["downloads"], key: "state") }
  public mutating func take(media: [String: Any]) { transfers["media"] = Self.states(media["items"], key: "state") }
  public mutating func take(uploads: [String: Any]) {
    var states: [String: Int] = [:]
    for item in uploads["items"] as? [Any] ?? [] {
      guard let item = item as? [String: Any] else { continue }
      states[item["problem"] == nil ? "waiting" : "failing", default: 0] += 1
    }
    transfers["upload"] = states
  }

  /// What `app.memoryUsage` answers.
  public mutating func take(memoryUsage report: [String: Any]) {
    var memory: [String: Int] = [:]
    for key in ["limit", "ceiling", "reserved", "peak", "promised", "waiting"] {
      if let value = Self.integer(report[key]) { memory[key] = Int(value) }
    }
    self.memory = memory
    var uses: [String: Int] = [:]
    for (use, value) in report["byUse"] as? [String: Any] ?? [:] {
      guard let bytes = Self.integer(value) else { continue }
      uses[MetricsText.label(use), default: 0] += Int(bytes)
    }
    memoryByUse = uses
    pressure = MetricsText.label(report["pressure"] as? String ?? "normal")
  }

  /// Events that say something went wrong, by kind. Their names and messages stay out.
  public mutating func count(event name: String) {
    let kind: String
    switch name {
    case "failed": kind = "torrent"
    case "webFailed": kind = "web"
    case "mediaFailed": kind = "media"
    case "problem": kind = "problem"
    case "watch.notify": kind = "watchedFolder"
    default: return
    }
    errors[kind, default: 0] += 1
  }

  /// A call that failed, by the code the bridge gives it, which is the name of the error's case.
  public mutating func count(callError code: String) {
    let label = MetricsText.label(code)
    let known = callErrors[label] != nil || callErrors.count < Self.distinctKinds
    callErrors[known ? label : "other", default: 0] += 1
  }

  static func states(_ value: Any?, key: String) -> [String: Int] {
    var result: [String: Int] = [:]
    for item in value as? [Any] ?? [] {
      guard let item = item as? [String: Any] else { continue }
      let state = MetricsText.label(item[key] as? String ?? "unknown")
      if result[state] == nil, result.count >= distinctKinds {
        result["other", default: 0] += 1
      } else {
        result[state, default: 0] += 1
      }
    }
    return result
  }

  static func double(_ value: Any?) -> Double? {
    if let number = value as? Double { return number.isFinite ? number : nil }
    if let number = value as? Int { return Double(number) }
    if let number = value as? NSNumber { return number.doubleValue.isFinite ? number.doubleValue : nil }
    return nil
  }

  static func integer(_ value: Any?) -> Int64? {
    if let number = value as? Int { return Int64(number) }
    if let number = value as? Int64 { return number }
    if let number = value as? Double, number.isFinite, abs(number) < 9.2e18 { return Int64(number) }
    if let number = value as? NSNumber { return number.int64Value }
    return nil
  }
}

/// The server's own numbers, and each person's engine.
public struct ServerNumbers: Sendable {
  public struct User: Sendable {
    /// Its place in the settings file, from 1.
    public var number: Int
    public var isRunning: Bool
    public var restarts: Int
    public var engine: EngineNumbers?

    public init(number: Int, isRunning: Bool, restarts: Int, engine: EngineNumbers?) {
      self.number = number
      self.isRunning = isRunning
      self.restarts = restarts
      self.engine = engine
    }
  }

  public var version: String
  public var uptime: Double
  public var resident: Int
  public var users: [User]
  public var streams: Int
  public var conversions: Int
  public var wrongSecrets: Int

  public init(version: String, uptime: Double, resident: Int, users: [User], streams: Int, conversions: Int, wrongSecrets: Int) {
    self.version = version
    self.uptime = uptime
    self.resident = resident
    self.users = users
    self.streams = streams
    self.conversions = conversions
    self.wrongSecrets = wrongSecrets
  }
}

/// Prometheus's text format (version 0.0.4). People are told apart by their place in the settings file, never by name.
public enum MetricsText {
  public static let contentType = "text/plain; version=0.0.4; charset=utf-8"

  /// A label's value made only of what Swirl's own names have: anything else becomes "other".
  public static func label(_ raw: String) -> String {
    guard (1...40).contains(raw.utf8.count), let first = raw.unicodeScalars.first, first.isASCII, first.properties.isAlphabetic,
      raw.unicodeScalars.allSatisfy({ $0.isASCII && ($0.properties.isAlphabetic || ("0"..."9").contains($0) || $0 == "_") })
    else { return "other" }
    return raw
  }

  /// A version such as "0.31" or "1.2.3-beta": digits, letters, dots, dashes and plus signs.
  static func version(_ raw: String) -> String {
    let kept = raw.unicodeScalars.filter { $0.isASCII && ($0.properties.isAlphabetic || ("0"..."9").contains($0) || ".-+".unicodeScalars.contains($0)) }
    return kept.isEmpty ? "unknown" : String(String.UnicodeScalarView(kept.prefix(32)))
  }

  public static func render(_ numbers: ServerNumbers) -> String {
    var out = Output()
    out.metric("swirl_build_info", "gauge", "The version that runs.") { $0.sample(["version": version(numbers.version)], 1) }
    out.metric("swirl_uptime_seconds", "gauge", "Seconds since the server started.") { $0.sample([:], numbers.uptime) }
    out.metric("swirl_server_resident_bytes", "gauge", "Memory of the server's own process.") { $0.sample([:], Double(numbers.resident)) }
    out.metric("swirl_users", "gauge", "People with an engine of their own.") { $0.sample([:], Double(numbers.users.count)) }
    out.metric("swirl_streams", "gauge", "Files played on other devices right now.") { $0.sample([:], Double(numbers.streams)) }
    out.metric("swirl_conversions", "gauge", "Conversions for other devices right now.") { $0.sample([:], Double(numbers.conversions)) }
    out.metric("swirl_wrong_secrets_total", "counter", "Addresses to play with a secret that's wrong or old.") {
      $0.sample([:], Double(numbers.wrongSecrets))
    }
    let users = numbers.users.sorted { $0.number < $1.number }
    func each(_ name: String, _ kind: String, _ help: String, _ value: (ServerNumbers.User, EngineNumbers) -> Double?) {
      out.metric(name, kind, help) { metric in
        for user in users {
          guard let engine = user.engine, let number = value(user, engine) else { continue }
          metric.sample(["user": "\(user.number)"], number)
        }
      }
    }
    out.metric("swirl_engine_up", "gauge", "Whether a person's engine runs.") { metric in
      for user in users { metric.sample(["user": "\(user.number)"], user.isRunning ? 1 : 0) }
    }
    out.metric("swirl_engine_restarts_total", "counter", "How often a person's engine was started again after it ended.") { metric in
      for user in users { metric.sample(["user": "\(user.number)"], Double(user.restarts)) }
    }
    each("swirl_download_bytes_per_second", "gauge", "Download speed.") { $1.downloadRate }
    each("swirl_upload_bytes_per_second", "gauge", "Upload speed.") { $1.uploadRate }
    each("swirl_downloaded_bytes_total", "counter", "Downloaded since the library was made.") { Double($1.downloaded) }
    each("swirl_uploaded_bytes_total", "counter", "Uploaded since the library was made.") { Double($1.uploaded) }
    each("swirl_peers", "gauge", "Connected peers.") { Double($1.peers) }
    each("swirl_listening", "gauge", "Whether the engine listens for peers.") { $1.isListening ? 1 : 0 }
    each("swirl_process_resident_bytes", "gauge", "Memory of the engine's process.") { Double($1.resident) }
    each("swirl_space_used_bytes", "gauge", "What a person's folders take.") { $1.spaceUsed.map(Double.init) }
    each("swirl_space_limit_bytes", "gauge", "The space a person has.") { $1.spaceLimit.map(Double.init) }
    each("swirl_space_full", "gauge", "Whether a person's space is full, so that downloads wait.") { $1.spaceLimit == nil ? nil : ($1.isSpaceFull ? 1 : 0) }
    out.metric("swirl_dht_nodes", "gauge", "Nodes the DHT knows.") { metric in
      for user in users {
        for (family, count) in (user.engine?.dhtNodes ?? [:]).sorted(by: { $0.key < $1.key }) {
          metric.sample(["user": "\(user.number)", "family": label(family)], Double(count))
        }
      }
    }
    out.metric("swirl_transfers", "gauge", "Transfers by kind and state.") { metric in
      for user in users {
        for (kind, states) in (user.engine?.transfers ?? [:]).sorted(by: { $0.key < $1.key }) {
          for (state, count) in states.sorted(by: { $0.key < $1.key }) {
            metric.sample(["user": "\(user.number)", "kind": label(kind), "state": label(state)], Double(count))
          }
        }
      }
    }
    out.metric("swirl_memory_bytes", "gauge", "The memory budget for what's on its way: limit, ceiling, reserved, peak and promised.") { metric in
      for user in users {
        for (part, bytes) in (user.engine?.memory ?? [:]).sorted(by: { $0.key < $1.key }) where part != "waiting" {
          metric.sample(["user": "\(user.number)", "part": label(part)], Double(bytes))
        }
      }
    }
    each("swirl_memory_waiting", "gauge", "Transfers that wait for memory.") { $1.memory["waiting"].map(Double.init) }
    out.metric("swirl_memory_use_bytes", "gauge", "Memory by what it's used for.") { metric in
      for user in users {
        for (use, bytes) in (user.engine?.memoryByUse ?? [:]).sorted(by: { $0.key < $1.key }) {
          metric.sample(["user": "\(user.number)", "use": label(use)], Double(bytes))
        }
      }
    }
    out.metric("swirl_memory_pressure", "gauge", "1 for the level the engine keeps to now: normal, warning or critical.") { metric in
      for user in users {
        guard let engine = user.engine else { continue }
        metric.sample(["user": "\(user.number)", "level": label(engine.pressure)], 1)
      }
    }
    out.metric("swirl_errors_total", "counter", "Errors by kind.") { metric in
      for user in users {
        for (kind, count) in (user.engine?.errors ?? [:]).sorted(by: { $0.key < $1.key }) {
          metric.sample(["user": "\(user.number)", "kind": label(kind)], Double(count))
        }
      }
    }
    out.metric("swirl_call_errors_total", "counter", "Calls that failed, by the error's code.") { metric in
      for user in users {
        for (code, count) in (user.engine?.callErrors ?? [:]).sorted(by: { $0.key < $1.key }) {
          metric.sample(["user": "\(user.number)", "code": label(code)], Double(count))
        }
      }
    }
    return out.text
  }

  private struct Output {
    var text = ""

    struct Metric {
      let name: String
      var lines: [String] = []

      mutating func sample(_ labels: [String: String], _ value: Double) {
        let pairs = labels.sorted { $0.key < $1.key }.map { "\($0.key)=\"\(MetricsText.escaped($0.value))\"" }
        lines.append("\(name)\(pairs.isEmpty ? "" : "{\(pairs.joined(separator: ","))}") \(MetricsText.number(value))")
      }
    }

    mutating func metric(_ name: String, _ kind: String, _ help: String, _ body: (inout Metric) -> Void) {
      var metric = Metric(name: name)
      body(&metric)
      text += "# HELP \(name) \(help)\n# TYPE \(name) \(kind)\n"
      for line in metric.lines { text += line + "\n" }
    }
  }

  static func escaped(_ value: String) -> String {
    value.replacing("\\", with: "\\\\").replacing("\"", with: "\\\"").replacing("\n", with: "\\n")
  }

  static func number(_ value: Double) -> String {
    guard value.isFinite else { return value.isNaN ? "NaN" : (value > 0 ? "+Inf" : "-Inf") }
    if value == value.rounded(), abs(value) < 1e15 { return String(Int64(value)) }
    return String(value)
  }
}
