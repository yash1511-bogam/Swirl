import Foundation
import Glibc
import OSLog
import ServerCore
import Synchronization
import TorrentCore

/// Swirl Server's own process: it starts an engine for each person, starts one again that ended, answers the status and
/// streaming addresses, and stops them all within its time. It does no transfers itself, so it stays small.
actor Supervisor: ServerHost {
  nonisolated let settings: ServerSettings
  nonisolated let people: [ServerPerson]
  private let starts: [Int: Data]
  private let executable: String
  private let environment: [String]
  private var engines: [Int: PersonEngine] = [:]
  /// Users whose engine can't run, with why, such as settings the engine refused.
  private var failed: [Int: String] = [:]
  private var links = PlayLinks()
  private var guesses = GuessLimit()
  private var streams = 0
  private var conversions = 0
  private var plan: StopPlan?
  private var isStarted = false
  /// Engines that start again after a restore (EngineRestart): asked to stop, then started at once, until they're ready.
  private var restarting: [Int: Restart] = [:]
  private enum Restart { case stopping, starting }
  private let began = ContinuousClock.now
  /// Read on the threads that read the engines' messages, so that their events reach it in order.
  private nonisolated let remote = Box<any RemoteAttachment>()
  /// What the interfaces of other programs and the command line hear of the engines (Compatibility+Server.swift).
  nonisolated let taps = EventTaps()
  private let log = Logger(subsystem: "Swirl", category: "Server")

  /// - Parameter starts: Each person's start message, by their number: options, settings, key and limits.
  init(settings: ServerSettings, starts: [Int: Data], executable: String, environment: [String]) {
    self.settings = settings
    self.starts = starts
    self.executable = executable
    self.environment = environment
    people = settings.users.map { ServerPerson(number: $0.number, name: $0.name, folders: [$0.downloads]) }
  }

  // MARK: Starting and stopping

  /// Starts every engine and waits until they're ready. What failed, by number.
  func start() async -> [Int: String] {
    for user in settings.users {
      let engine = PersonEngine(
        number: user.number,
        onEvent: { [remote, taps] number, name, json in
          if taps.take(number, name, json) { remote.value?.event(user: number, name: name, json: json) }
        },
        onExit: { [weak self] number, code in Task { [weak self] in await self?.exited(number, code) } })
      engines[user.number] = engine
      launch(engine)
    }
    var problems: [Int: String] = [:]
    await withTaskGroup(of: (Int, String?).self) { group in
      for (number, engine) in engines {
        group.addTask { (number, await engine.ready(within: .seconds(180))) }
      }
      for await (number, problem) in group {
        if let problem { problems[number] = problem }
      }
    }
    for (number, problem) in problems {
      failed[number] = problem
      engines[number]?.signal(SIGKILL)
    }
    isStarted = true
    return problems
  }

  private func launch(_ engine: PersonEngine) {
    guard let start = starts[engine.number] else { return }
    do {
      try engine.launch(start, executable: executable, environment: environment)
    } catch {
      failed[engine.number] = "\(error)"
      log.error("The engine of user \(engine.number, privacy: .public) can't be started: \(error.kindForLog, privacy: .public)")
    }
  }

  /// An engine ended. Unless the server stops, or its settings are wrong, it starts again after a while: one second, then
  /// twice as long each time, at most a minute, and from the start again once it ran for ten minutes.
  private func exited(_ number: Int, _ code: Int32) async {
    links.forget(user: number)
    if var plan {
      plan.stopped(number)
      self.plan = plan
      return
    }
    guard isStarted, failed[number] == nil, let engine = engines[number] else { return }
    // One that stopped to start again starts at once, without waiting as after a crash.
    if restarting[number] == .stopping {
      restarting[number] = .starting
      log.notice("The engine of user \(number, privacy: .public) starts again, for what a restore brought")
      launch(engine)
      if let problem = await engine.ready(within: .seconds(180)) {
        log.error("The engine of user \(number, privacy: .public) didn't start again: \(problem, privacy: .private)")
        if engine.problem == nil { engine.signal(SIGKILL) }
      }
      if restarting[number] == .starting { restarting[number] = nil }
      return
    }
    // A start of its own that ended goes the usual way.
    restarting[number] = nil
    // Settings it refused (78) or a start message it couldn't read (64) don't get better by trying again (RestartPlan).
    guard let wait = RestartPlan.wait(code: code, uptime: engine.uptime, restarts: engine.restarts) else {
      failed[number] = "ended with code \(code)"
      log.error("The engine of user \(number, privacy: .public) ended with code \(code, privacy: .public) and isn't started again")
      return
    }
    log.error("The engine of user \(number, privacy: .public) ended with code \(code, privacy: .public): it starts again in \(wait.components.seconds, privacy: .public) s")
    try? await Task.sleep(for: wait)
    guard plan == nil else { return }
    launch(engine)
    if let problem = await engine.ready(within: .seconds(180)) {
      log.error("The engine of user \(number, privacy: .public) didn't start again: \(problem, privacy: .private)")
      // One that said what's wrong ends by itself, and its code says whether to try again (78 and 64 don't).
      if engine.problem == nil { engine.signal(SIGKILL) }
    }
  }

  /// Stops everything within `stop-within`: every engine saves and tells its trackers, and what's left at the end is ended.
  func stop() async {
    guard plan == nil else { return hurry() }
    SystemNotify.send("STOPPING=1")
    log.notice("Stopping")
    await remote.value?.stop()
    let running = Set(engines.filter { $0.value.phase != .stopped }.map(\.key))
    plan = StopPlan(engines: running, started: now, within: Double(settings.stopWithin))
    while let current = plan, !current.isDone {
      var step = current
      for action in step.steps(at: now) { perform(action) }
      plan = step
      // Engines that end are taken off the plan by `exited`, so this looks often.
      try? await Task.sleep(for: .milliseconds(100))
      if let latest = plan, latest.nextCheck(after: now) == nil, !latest.isDone {
        // Everything was done, and nothing is left to do but wait for the kernel.
        try? await Task.sleep(for: .milliseconds(200))
        break
      }
    }
    log.notice("Stopped")
  }

  /// A second signal while stopping.
  private func hurry() {
    guard var plan else { return }
    for action in plan.hurry() { perform(action) }
    self.plan = plan
  }

  private func perform(_ step: StopPlan.Step) {
    switch step {
    case .ask(let numbers): for number in numbers { engines[number]?.askToStop() }
    case .terminate(let numbers): for number in numbers { engines[number]?.signal(SIGTERM) }
    case .kill(let numbers):
      for number in numbers {
        log.error("The engine of user \(number, privacy: .public) didn't stop in time")
        engines[number]?.signal(SIGKILL)
      }
    }
  }

  var isStopping: Bool { plan != nil }

  // MARK: Remote control

  /// Where remote control attaches (RemoteSeam.swift).
  func attach(_ attachment: any RemoteAttachment) async throws {
    remote.set(attachment)
    try await attachment.start(self)
  }

  nonisolated func watch(user: Int, events: Set<String>?, all: Bool) async {
    taps.setRemote(user, events == nil && !all ? nil : EventTaps.Choice(events: events ?? [], all: all))
    await applyWatch(user)
  }

  /// Tells a person's engine what remote control and the other programs' interfaces watch together.
  func applyWatch(_ user: Int) {
    let union = taps.union(user)
    engines[user]?.watch(union.events.isEmpty && !union.all ? nil : union.events, all: union.all)
  }

  nonisolated func call(user: Int, method: String, arguments: Data) async -> Data {
    let answer = await engineCall(user: user, method: method, arguments: arguments)
    guard ["torrent.streamURL", "media.playURL", "cloud.playURL"].contains(method) else { return answer }
    return await playable(answer, user: user)
  }

  nonisolated func engineCall(user: Int, method: String, arguments: Data) async -> Data {
    let answer: Data
    switch await admit(user: user, method: method) {
    case .refused(let refusal): return refusal
    case .admitted(let engine, let id): answer = await engine.call(reserved: id, method, arguments)
    }
    guard EngineRestart.afterwards.contains(method) else { return answer }
    return await settle(answer, user: user)
  }

  /// A call that may go to its engine, with its number there, or the answer it gets instead.
  private enum Admission: Sendable {
    case admitted(PersonEngine, Int)
    case refused(Data)
  }

  /// Checks for a restart and puts the call among those its engine has under way in one step, with nothing in between that
  /// waits, so that a restart `settle` decides on either refuses the call or sees it and waits for it.
  private func admit(user: Int, method: String) -> Admission {
    guard let engine = engines[user] else { return .refused(PersonEngine.notRunning) }
    // While it starts again, every call gets the same answer, also from the old engine's last seconds.
    guard restarting[user] == nil else { return .refused(PersonEngine.restarting) }
    guard let id = engine.reserve(method) else { return .refused(PersonEngine.notRunning) }
    return .admitted(engine, id)
  }

  /// After a restore or an import: what waits for the engine's next start goes in place now, by starting it again, when that
  /// cuts nothing off. The answer says which (EngineRestart), for every way it came: remote control, the web page and `swirl`.
  /// A start that's under way already, after another restore, takes this one's too: the engine stops only after it answered.
  private func settle(_ answer: Data, user: Int) async -> Data {
    guard EngineRestart.succeeded(answer), let engine = engines[user] else { return answer }
    // An engine that stops to start again has nothing more to say about its backups.
    var facts: (waits: Bool, work: String?) = (false, nil)
    if restarting[user] == nil { facts = EngineRestart.backupFacts(await engine.call("backup.state", Data("{}".utf8))) }
    let decision = EngineRestart.decide(
      waits: EngineRestart.waits(answer) || facts.waits, isStopping: plan != nil, isRestarting: restarting[user] != nil,
      isRunning: isStarted && engine.phase == .running && failed[user] == nil, work: facts.work, calls: engine.callsUnderWay)
    if decision == .restart { restart(user) }
    return EngineRestart.answer(answer, decision)
  }

  /// Starts a person's engine again at once: it stops and saves its transfers as when the server stops, and what a restore left
  /// for its next start goes in place as it starts (`exited`). Devices see it in the `backups` state, which says `restarting`.
  private func restart(_ number: Int) {
    guard let engine = engines[number], engine.phase == .running, restarting[number] == nil, plan == nil else { return }
    restarting[number] = .stopping
    engine.askToRestart()
    // Saving everything may take longer than the server's own stop, but not for ever.
    let pid = engine.pid, within = max(settings.stopWithin, 30)
    Task { [weak self] in
      try? await Task.sleep(for: .seconds(within))
      await self?.endRestart(number, pid: pid)
    }
  }

  /// An engine that was asked to start again and is still the same process after that time is ended, and starts as it would.
  /// Async, so that the timer's call awaits it however that task is isolated.
  private func endRestart(_ number: Int, pid: pid_t) async {
    guard restarting[number] == .stopping, let engine = engines[number], engine.pid == pid else { return }
    log.error("The engine of user \(number, privacy: .public) didn't stop in time to start again")
    engine.signal(SIGKILL)
  }

  func playAddress(user: Int, for url: String) -> String? {
    guard !settings.streaming.isEmpty, let base = settings.streamingAddress, let path = playPath(user: user, local: url) else { return nil }
    return base + path
  }

  func webPlayPath(user: Int, for url: String) -> String? { playPath(user: user, local: url) }

  /// The engine's address of a file, which only works on the server, becomes the server's own with a secret for it.
  private func playable(_ answer: Data, user: Int) -> Data {
    guard let object = (try? JSONSerialization.jsonObject(with: answer)) as? [String: Any], var ok = object["ok"] as? [String: Any],
      let local = ok["url"] as? String, let path = playPath(user: user, local: local)
    else { return answer }
    ok["url"] = (settings.streamingAddress ?? "") + path
    ok["conversions"] = settings.conversions > 0 ? PlayServer.profiles.map(\.name) : []
    return (try? JSONSerialization.data(withJSONObject: ["ok": ok], options: [.withoutEscapingSlashes])) ?? answer
  }

  /// `/play/<secret>/<name>` for an address of the engine's on this computer, with a secret for it.
  private func playPath(user: Int, local: String) -> String? {
    guard let url = URL(string: local), url.host == "127.0.0.1", url.port != nil else { return nil }
    let secret = links.make(user: user, target: local, now: now)
    let name = url.lastPathComponent.isEmpty ? "file" : url.lastPathComponent
    return "/play/\(secret)/\(name.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? "file")"
  }

  private var now: Double {
    let elapsed = began.duration(to: .now)
    return Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
  }

  nonisolated func play(_ head: HTTPRequestHead, peer: String, to client: Int32) async {
    await PlayServer.serve(head, peer: peer, client: client, supervisor: self)
  }

  /// The engine's address for a secret, or nil when it's wrong or old. Who guesses too often waits.
  func open(_ secret: String, peer: String) -> PlayLinks.Link? {
    let time = now
    guard !guesses.isBlocked(peer, now: time) else { return nil }
    guard let link = links.open(secret, now: time) else {
      guesses.wrong(peer, now: time)
      return nil
    }
    return link
  }

  func beginStream(converting: Bool) -> Bool {
    if converting {
      guard conversions < settings.conversions else { return false }
      conversions += 1
    } else {
      guard streams < 64 else { return false }
    }
    streams += 1
    return true
  }

  func endStream(converting: Bool) {
    streams = max(streams - 1, 0)
    if converting { conversions = max(conversions - 1, 0) }
  }

  // MARK: Status

  func health() -> (isHealthy: Bool, text: String) {
    if plan != nil { return (false, "stopping") }
    guard isStarted else { return (false, "starting") }
    // One that starts again after a restore is back within moments.
    let down = settings.users.map(\.number).filter { engines[$0]?.phase != .running && restarting[$0] == nil }
    return down.isEmpty ? (true, "ok") : (false, "not running: user " + down.map(String.init).joined(separator: ", user "))
  }

  /// What `/status` answers, as JSON: no names, no addresses.
  func status() -> Data {
    let running = engines.values.filter { $0.phase == .running }.count
    let object: [String: Any] = [
      "version": Version.number, "uptime": Int(now), "users": settings.users.count, "running": running, "failed": failed.count,
      "stopping": plan != nil, "streams": streams, "conversions": conversions,
    ]
    return (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data("{}".utf8)
  }

  func numbers() async -> ServerNumbers {
    var users: [ServerNumbers.User] = []
    let all = engines
    await withTaskGroup(of: ServerNumbers.User.self) { group in
      for (number, engine) in all {
        group.addTask {
          let isRunning = engine.phase == .running
          var numbers: EngineNumbers?
          if isRunning { numbers = await engine.numbers(within: .seconds(3)) }
          return ServerNumbers.User(number: number, isRunning: isRunning, restarts: engine.restarts, engine: numbers)
        }
      }
      for await user in group { users.append(user) }
    }
    return ServerNumbers(
      version: Version.number, uptime: now, resident: Posix.residentBytes(), users: users, streams: streams, conversions: conversions,
      wrongSecrets: guesses.total)
  }

  /// The settings file was read again (SIGHUP): what changed in each person's settings applies now. Everything else, such
  /// as folders, people and addresses, applies at the next start.
  func reload(_ newer: ServerSettings) {
    for user in newer.users {
      guard let old = settings.users.first(where: { $0.name == user.name }), let engine = engines[old.number] else { continue }
      engine.apply(user.settings.json)
    }
    if newer.users.map(\.name) != settings.users.map(\.name) || newer.status != settings.status || newer.streaming != settings.streaming
      || newer.data != settings.data || newer.keys != settings.keys || newer.remote != settings.remote || newer.web != settings.web
    {
      log.notice("Changes to people, folders, addresses, keys, remote control or the web page apply at the next start")
    }
  }
}
