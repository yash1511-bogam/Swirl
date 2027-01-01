import CloudStorage
import Foundation
import Glibc
import OSLog
import ServerCore
import SwirlBridge
import Synchronization
import TorrentCore

/// One person's engine, in a process of its own that the server starts as `swirl-server engine`: the same engine, shared model
/// and dispatcher as the Android app, with this person's folders, settings, key and space. Messages from the server come on
/// descriptor 3 and go back on 4 (`Frame`); its log is the server's standard error.
@MainActor
enum EngineChild {
  struct Start: Decodable {
    var user: Int
    /// `EngineHost.start`'s options, as Android's app gives them.
    var options: [String: JSONAny]
    var key: Data?
    /// The settings of the file, which the server checked already.
    var settings: [String: JSONAny]
    var memory: Int?
    var space: Int64?
    var logLevel: String
    var journal: Bool
    var version: String
  }

  static let log = Logger(subsystem: "Swirl", category: "Engine")
  private static var link: ParentLink?
  private static var relay: EventRelay?
  private static var space: SpaceWatch?
  private static var user = 0
  private static var dataFolder = URL(filePath: "/")
  /// Sizes of torrents that were looked at, by token, to know whether one still fits.
  private static var inspected: [String: Int64] = [:]

  /// Waits for the first message, and then for the end.
  private static var waiting: CheckedContinuation<Data?, Never>?

  static func run() async -> Int32 {
    signal(SIGPIPE, SIG_IGN)
    let first = await withCheckedContinuation { (continuation: CheckedContinuation<Data?, Never>) in
      waiting = continuation
      link = ParentLink(input: 3, output: 4) { frame in EngineChild.received(frame) }
    }
    guard let link, let first, let start = try? JSONDecoder().decode(Start.self, from: first) else {
      FileHandle.standardError.write(Data("swirl-server engine: this is started by swirl-server itself.\n".utf8))
      return 64
    }
    user = start.user
    Logging.use(level: start.logLevel, journal: start.journal, user: start.user)
    // What went wrong reaches the server before the process ends.
    func fail(_ message: String, _ code: Int32) -> Int32 {
      link.send(Frame.message("problem", ["message": message, "fatal": true]))
      link.flush()
      return code
    }
    let options = start.options.mapValues(\.value)
    guard let data = options["dataDir"] as? String, let cache = options["cacheDir"] as? String, let downloads = options["downloadDir"] as? String else {
      return fail("The start options have no folders.", 70)
    }
    dataFolder = URL(filePath: data, directoryHint: .isDirectory)
    // Foundation finds the person's preferences in these, before anything reads them.
    for (name, value) in [("HOME", data), ("TMPDIR", cache), ("XDG_CONFIG_HOME", data + "/.config"), ("XDG_DATA_HOME", data + "/.local/share"), ("XDG_CACHE_HOME", cache)] {
      setenv(name, value, 1)
    }
    do {
      for (folder, mode) in [(data, 0o700), (cache, 0o700), (downloads, 0o750)] {
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: mode])
      }
    } catch {
      // The server logs this, so it says the kind of error rather than the folder, which can have the person's name.
      return fail("A folder of user \(start.user) can't be made (\(error.kindForLog))", 73)
    }
    Rollback.keep(in: dataFolder, version: start.version)
    version = start.version

    // The file's settings that are new or changed, before the engine first connects.
    let fileSettings = start.settings.mapValues(\.value)
    let recordURL = dataFolder.appending(path: FileSettings.recordName)
    let changed = FileSettings.changed(fileSettings, since: FileSettings.load(recordURL))
    do {
      let values = fileSettings.filter { changed.contains($0.key) }
      try EngineHost.applyBeforeStart(try JSONSerialization.data(withJSONObject: values), downloadFolder: downloads)
      try FileSettings.save(FileSettings.record(fileSettings), to: recordURL)
    } catch {
      return fail("The settings of user \(start.user) can't be applied (\(error.kindForLog))", 78)
    }

    EngineHost.limitMemory(to: start.memory)
    let keys = start.key.flatMap { try? ServerKeys(key: $0) }
    let relay = EventRelay(link: link)
    self.relay = relay
    do {
      try EngineHost.start(options: try JSONSerialization.data(withJSONObject: options), keys: keys, events: { name, json in relay.take(name, json) })
    } catch {
      return fail("The engine of user \(start.user) didn't start (\(error.kindForLog))", 70)
    }
    if let limit = start.space {
      let watch = SpaceWatch(limit: limit, folders: [data, downloads, cache], relay: relay)
      space = watch
      watch.start()
    }
    PressureWatch.start()
    log.notice("Engine \(start.user, privacy: .public) is ready")
    link.send(Frame.message("ready"))

    // A signal stops it the same way as the server's message.
    let signals = DispatchQueue(label: "Swirl.signals")
    for each in [SIGTERM, SIGINT] {
      signal(each, SIG_IGN)
      let source = DispatchSource.makeSignalSource(signal: each, queue: signals)
      // Sendable, so that the handler isn't the main actor's: it runs on the signals' queue.
      source.setEventHandler { @Sendable in link.interrupt() }
      source.resume()
      Signals.keep(source)
    }
    // Until the server says to stop, or it's gone: either way, everything is saved then.
    _ = await withCheckedContinuation { (continuation: CheckedContinuation<Data?, Never>) in
      if isStopping { continuation.resume(returning: nil) } else { waiting = continuation }
    }
    log.notice("Engine \(start.user, privacy: .public) stops")
    space?.stop()
    PressureWatch.stop()
    await EngineHost.stop()
    link.send(Frame.message("stopped"))
    link.flush()
    return 0
  }

  private static var isStarted = false
  private static var isStopping = false

  /// Each message from the server, in order; nil when it's gone.
  static func received(_ frame: Data?) {
    if !isStarted {
      isStarted = true
      waiting?.resume(returning: frame)
      waiting = nil
      return
    }
    guard !isStopping else { return }
    if let frame, !handle(frame) { return }
    isStopping = true
    waiting?.resume(returning: nil)
    waiting = nil
  }

  /// One message from the server. True for the one that says to stop.
  private static func handle(_ frame: Data) -> Bool {
    guard let message = (try? JSONSerialization.jsonObject(with: frame)) as? [String: Any], let type = message["type"] as? String else { return false }
    let id = message["id"] as? Int ?? 0
    switch type {
    case "call":
      let method = message["method"] as? String ?? ""
      let arguments = (try? JSONSerialization.data(withJSONObject: message["arguments"] as? [String: Any] ?? [:])) ?? Data("{}".utf8)
      Task { @MainActor in
        let answer = await call(method, arguments)
        link?.send(Frame.message("answer", ["id": id], raw: "answer", answer))
      }
    case "numbers":
      Task { @MainActor in
        let numbers = await self.numbers()
        let json = (try? JSONEncoder().encode(numbers)) ?? Data("{}".utf8)
        link?.send(Frame.message("numbers", ["id": id], raw: "numbers", json))
      }
    case "watch":
      relay?.watch((message["events"] as? [String]).map { Set($0) }, all: message["all"] as? Bool ?? false)
    case "settings":
      // As JSON, which goes from here to the task as it is.
      let values = (try? JSONSerialization.data(withJSONObject: message["settings"] as? [String: Any] ?? [:])) ?? Data("{}".utf8)
      Task { @MainActor in await reload(values) }
    case "stop": return true
    case "restart":
      // The same stop, which saves everything; the server starts the engine again once it ended (EngineRestart).
      relay?.restarts()
      return true
    default: break
    }
    return false
  }

  /// A call of the bridge, with this person's space in mind.
  private static func call(_ method: String, _ arguments: Data) async -> Data {
    if let refusal = space?.refusal(method, arguments, sizes: inspected) {
      relay?.countCallError("spaceFull")
      return refusal
    }
    // From afar the report has none of the device's words about itself, so the server's go in (EngineChild+About.swift).
    let given = method == "diagnostics.report" ? ServerAbout.filling(arguments, with: about) : arguments
    let answer = await EngineHost.call(method, arguments: given)
    if let problem = Self.errorCode(answer) {
      relay?.countCallError(problem)
    } else if method == "torrent.inspect", let object = (try? JSONSerialization.jsonObject(with: answer)) as? [String: Any],
      let ok = object["ok"] as? [String: Any], let token = ok["token"] as? String
    {
      if inspected.count >= 16 { inspected.removeAll() }
      inspected[token] = (ok["totalSize"] as? NSNumber)?.int64Value
    }
    return answer
  }

  static func errorCode(_ answer: Data) -> String? {
    // Answers that worked start with {"ok", and only failed ones are read.
    guard answer.starts(with: Data("{\"error\"".utf8)), let object = (try? JSONSerialization.jsonObject(with: answer)) as? [String: Any],
      let error = object["error"] as? [String: Any]
    else { return nil }
    return error["code"] as? String ?? "unknown"
  }

  private static func numbers() async -> EngineNumbers {
    var numbers = relay?.numbers() ?? EngineNumbers()
    let usage = await EngineHost.call("app.memoryUsage", arguments: Data("{}".utf8))
    if let object = (try? JSONSerialization.jsonObject(with: usage)) as? [String: Any], let report = object["ok"] as? [String: Any] {
      numbers.take(memoryUsage: report)
    }
    numbers.resident = Posix.residentBytes()
    if let space {
      numbers.spaceUsed = space.used
      numbers.spaceLimit = space.rule.limit
      numbers.isSpaceFull = space.rule.isFull
    }
    return numbers
  }

  /// The settings file changed, and the server was told to read it again: what changed in it applies now.
  private static func reload(_ json: Data) async {
    guard let values = (try? JSONSerialization.jsonObject(with: json)) as? [String: Any] else { return }
    let recordURL = dataFolder.appending(path: FileSettings.recordName)
    let changed = FileSettings.changed(values, since: FileSettings.load(recordURL))
    guard !changed.isEmpty else { return }
    let changes = values.filter { changed.contains($0.key) }
    guard let json = try? JSONSerialization.data(withJSONObject: changes) else { return }
    let answer = await EngineHost.call("settings.set", arguments: json)
    if errorCode(answer) != nil {
      log.error("Changed settings of user \(user, privacy: .public) weren't applied")
      return
    }
    try? FileSettings.save(FileSettings.record(values), to: recordURL)
    log.notice("Applied \(changed.count, privacy: .public) changed settings of user \(user, privacy: .public)")
  }
}

/// Any JSON value, to decode the start message's objects and hand them on as JSON again.
struct JSONAny: Decodable, @unchecked Sendable {
  let value: Any

  init(from decoder: any Decoder) throws {
    let container = try decoder.singleValueContainer()
    if container.decodeNil() {
      value = NSNull()
    } else if let flag = try? container.decode(Bool.self) {
      value = flag
    } else if let whole = try? container.decode(Int.self) {
      value = whole
    } else if let number = try? container.decode(Double.self) {
      value = number
    } else if let text = try? container.decode(String.self) {
      value = text
    } else if let list = try? container.decode([JSONAny].self) {
      value = list.map(\.value)
    } else {
      value = try container.decode([String: JSONAny].self).mapValues(\.value)
    }
  }
}

/// The two pipes to the server: messages come in order on the main actor, and go out in order without ever holding up the
/// engine.
final class ParentLink: Sendable {
  private let output: Int32
  private let queue = DispatchQueue(label: "Swirl.toServer")
  /// What's waiting to be written. Past 64 MB, events are dropped, since the server isn't reading.
  private let pending = Mutex(0)
  private let deliver: @Sendable @MainActor (Data?) -> Void

  init(input: Int32, output: Int32, deliver: @escaping @Sendable @MainActor (Data?) -> Void) {
    self.output = output
    self.deliver = deliver
    let thread = Thread {
      var reader = FrameReader()
      reading: while let data = Posix.read(input) {
        reader.append(data)
        do {
          while let frame = try reader.next() { DispatchQueue.main.async { MainActor.assumeIsolated { deliver(frame) } } }
        } catch {
          break reading
        }
      }
      DispatchQueue.main.async { MainActor.assumeIsolated { deliver(nil) } }
    }
    thread.name = "Swirl.fromServer"
    thread.start()
  }

  func send(_ frame: Data, droppable: Bool = false) {
    let isTaken = pending.withLock { bytes -> Bool in
      if droppable, bytes > 64 << 20 { return false }
      bytes += frame.count
      return true
    }
    guard isTaken else { return }
    queue.async { [self] in
      Posix.writeAll(output, frame)
      pending.withLock { $0 -= frame.count }
    }
  }

  /// Waits until everything that was sent is written.
  func flush() { queue.sync {} }

  /// As if the server had said to stop.
  func interrupt() {
    let deliver = self.deliver
    DispatchQueue.main.async { MainActor.assumeIsolated { deliver(Data(#"{"type":"stop"}"#.utf8)) } }
  }
}

/// The engine's events: counted for the numbers, kept for the space, and passed on to the server when it watches them for
/// remote control.
final class EventRelay: Sendable {
  private struct State {
    var watched: Set<String> = []
    var watchesAll = false
    var latest: [String: Data] = [:]
    var numbers = EngineNumbers()
    /// Stopping to start again, which the `backups` state says from then on.
    var isRestarting = false
  }

  /// Read when the numbers are asked for, rather than at each change, and given at once to whoever starts to watch them, such as
  /// remote control, which would otherwise wait for their next change.
  static let kept: Set<String> = [
    "update", "web", "media", "uploads", "feeds", "feedRules", "cloud", "settings", "categories", "route", "backups", "watchedFolders",
  ]

  private let link: ParentLink
  private let state = Mutex(State())

  init(link: ParentLink) { self.link = link }

  func take(_ name: String, _ json: Data) {
    let json = name == "backups" && state.withLock({ $0.isRestarting }) ? Self.restarting(json) : json
    let isWatched = state.withLock { state -> Bool in
      if Self.kept.contains(name) { state.latest[name] = json }
      state.numbers.count(event: name)
      return state.watchesAll || state.watched.contains(name)
    }
    if isWatched { link.send(Frame.message("event", ["name": name], raw: "value", json), droppable: true) }
  }

  /// Something the server itself tells the person, such as that their space is full, as the bridge's own `problem` event.
  func announce(_ name: String, _ value: [String: Any]) {
    guard let json = try? JSONSerialization.data(withJSONObject: value) else { return }
    take(name, json)
  }

  /// The engine stops to start again after a restore: its `backups` state says `restarting` from now on, so that remote control's
  /// devices and the web page show it at once, until the next engine's own state takes its place.
  func restarts() {
    let latest = state.withLock { state -> Data? in
      state.isRestarting = true
      return state.latest["backups"]
    }
    take("backups", latest ?? Data("{}".utf8))
  }

  /// A `backups` state with `restarting`.
  static func restarting(_ json: Data) -> Data {
    var object = (try? JSONSerialization.jsonObject(with: json)) as? [String: Any] ?? [:]
    object["restarting"] = true
    return (try? JSONSerialization.data(withJSONObject: object, options: [.withoutEscapingSlashes])) ?? json
  }

  func watch(_ names: Set<String>?, all: Bool) {
    let newly = state.withLock { state -> [(String, Data)] in
      let before = state.watched, wasAll = state.watchesAll
      state.watched = names ?? []
      state.watchesAll = all
      return state.latest.filter { name, _ in (all || state.watched.contains(name)) && !(wasAll || before.contains(name)) }.map { ($0.key, $0.value) }
    }
    for (name, json) in newly { link.send(Frame.message("event", ["name": name], raw: "value", json), droppable: true) }
  }

  func countCallError(_ code: String) { state.withLock { $0.numbers.count(callError: code) } }

  func latest(_ name: String) -> [String: Any]? {
    guard let data = state.withLock({ $0.latest[name] }) else { return nil }
    return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
  }

  func numbers() -> EngineNumbers {
    let (numbers, latest) = state.withLock { ($0.numbers, $0.latest) }
    var result = numbers
    func object(_ name: String) -> [String: Any]? { latest[name].flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] } }
    if let update = object("update") { result.take(update: update) }
    if let web = object("web") { result.take(web: web) }
    if let media = object("media") { result.take(media: media) }
    if let uploads = object("uploads") { result.take(uploads: uploads) }
    return result
  }
}

/// Signal sources stay as long as the process. They're made on the main actor, which keeps them too, since a source isn't Sendable.
@MainActor
enum Signals {
  private static var sources: [any DispatchSourceSignal] = []
  static func keep(_ source: any DispatchSourceSignal) { sources.append(source) }
}
