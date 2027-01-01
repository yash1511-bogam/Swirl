import Foundation
import Glibc
import OSLog
import ServerCore
import Synchronization

/// One person's engine as the server sees it: its process (`swirl-server engine`), the messages to and from it, and what waits
/// for an answer. Several people never share an engine, a library or a process, so one can't see or slow down another's.
final class PersonEngine: Sendable {
  enum Phase: Sendable, Equatable {
    case starting, running, stopped
  }

  private struct State {
    var pid: pid_t = 0
    var phase = Phase.stopped
    var toEngine: Int32 = -1
    var next = 1
    var answers: [Int: CheckedContinuation<Data, Never>] = [:]
    /// The method of each call that waits for its answer, so that a new start doesn't cut off work that can't be asked for again.
    var methods: [Int: String] = [:]
    var numbers: [Int: CheckedContinuation<EngineNumbers?, Never>] = [:]
    var ready: CheckedContinuation<String?, Never>?
    /// Which wait for `ready` is the latest, so that an earlier one's time limit doesn't end it.
    var readyRound = 0
    var problem: String?
    var restarts = 0
    var since: ContinuousClock.Instant?
    /// What the server watches, which an engine that starts again is told as well.
    var watched: (events: [String], all: Bool)?
  }

  let number: Int
  private let state = Mutex(State())
  private let writer: DispatchQueue
  private let onEvent: @Sendable (Int, String, Data) -> Void
  private let onExit: @Sendable (Int, Int32) -> Void
  private let log = Logger(subsystem: "Swirl", category: "Server")

  static let notRunning = Data(#"{"error":{"message":"The engine isn’t running.","code":"notRunning"}}"#.utf8)
  /// While it starts again after a restore (EngineRestart).
  static let restarting = Data(#"{"error":{"message":"Swirl Server is starting again. Try again in a moment.","code":"restarting"}}"#.utf8)

  init(number: Int, onEvent: @escaping @Sendable (Int, String, Data) -> Void, onExit: @escaping @Sendable (Int, Int32) -> Void) {
    self.number = number
    self.onEvent = onEvent
    self.onExit = onExit
    writer = DispatchQueue(label: "Swirl.toEngine.\(number)")
  }

  var phase: Phase { state.withLock { $0.phase } }
  var pid: pid_t { state.withLock { $0.pid } }
  var restarts: Int { state.withLock { $0.restarts } }
  /// What the engine said went wrong as it started, if it did. It then ends by itself, with a code that says why.
  var problem: String? { state.withLock { $0.problem } }
  /// How long it has run since it last started.
  var uptime: Duration? { state.withLock { $0.since.map { $0.duration(to: .now) } } }
  /// The methods of the calls it still has to answer.
  var callsUnderWay: [String] { state.withLock { Array($0.methods.values) } }

  /// Starts the process and gives it its start message, which has its folders, settings and key.
  func launch(_ start: Data, executable: String, environment: [String]) throws {
    let toEngine = try Posix.pipe()
    let fromEngine: (read: Int32, write: Int32)
    do {
      fromEngine = try Posix.pipe()
    } catch {
      close(toEngine.read)
      close(toEngine.write)
      throw error
    }
    let pid: pid_t
    do {
      pid = try Posix.spawn(executable, ["engine"], environment: environment, descriptors: [(0, Self.null), (1, 2), (2, 2), (3, toEngine.read), (4, fromEngine.write)])
    } catch {
      for each in [toEngine.read, toEngine.write, fromEngine.read, fromEngine.write] { close(each) }
      throw error
    }
    close(toEngine.read)
    close(fromEngine.write)
    state.withLock {
      if $0.since != nil { $0.restarts += 1 }
      $0.pid = pid
      $0.phase = .starting
      $0.toEngine = toEngine.write
      $0.problem = nil
      $0.since = .now
    }
    Reaper.watch(pid) { [weak self] status in self?.exited(status) }
    // It closes its end itself once the engine is gone, so that the number can't belong to something else meanwhile.
    let reader = Thread { [weak self] in
      var frames = FrameReader()
      reading: while let data = Posix.read(fromEngine.read) {
        frames.append(data)
        do {
          while let frame = try frames.next() { self?.received(frame) }
        } catch {
          break reading
        }
      }
      close(fromEngine.read)
    }
    reader.name = "Swirl.fromEngine.\(number)"
    reader.start()
    send(Frame.encode(start))
    if let watched = state.withLock({ $0.watched }) { send(Frame.message("watch", ["events": watched.events, "all": watched.all])) }
  }

  /// /dev/null, for the engine's standard input.
  private static let null: Int32 = open("/dev/null", O_RDWR | O_CLOEXEC)

  /// Waits until the engine says it's ready: nil then, or what went wrong.
  func ready(within timeout: Duration) async -> String? {
    await withCheckedContinuation { continuation in
      let (answer, round) = state.withLock { state -> (String??, Int) in
        switch state.phase {
        case .running: return (.some(nil), 0)
        case .stopped: return (.some(state.problem ?? "ended"), 0)
        case .starting:
          state.ready = continuation
          state.readyRound += 1
          return (.none, state.readyRound)
        }
      }
      if let answer { return continuation.resume(returning: answer) }
      Task { [weak self] in
        try? await Task.sleep(for: timeout)
        self?.finishReady("didn’t start within \(timeout.components.seconds) seconds", round: round)
      }
    }
  }

  /// - Parameter round: Only that wait, for a time limit; nil for whichever waits.
  private func finishReady(_ problem: String?, round: Int? = nil) {
    let waiting = state.withLock { state -> CheckedContinuation<String?, Never>? in
      guard round == nil || round == state.readyRound else { return nil }
      defer { state.ready = nil }
      return state.ready
    }
    waiting?.resume(returning: problem)
  }

  /// A call to the bridge's dispatcher in the engine.
  func call(_ method: String, _ arguments: Data) async -> Data {
    guard let id = reserve(method) else { return Self.notRunning }
    return await call(reserved: id, method, arguments)
  }

  /// A number for a call, with its method among `callsUnderWay` from now on, so that whoever looks next sees it: nil when the
  /// engine isn't running. `call(reserved:)` has to follow.
  func reserve(_ method: String) -> Int? {
    state.withLock { state -> Int? in
      guard state.phase == .running else { return nil }
      let id = state.next
      state.next += 1
      state.methods[id] = method
      return id
    }
  }

  /// Sends a call that `reserve` numbered, and waits for its answer. An engine that ended in between answers `notRunning`.
  func call(reserved id: Int, _ method: String, _ arguments: Data) async -> Data {
    let members = (try? JSONSerialization.jsonObject(with: arguments)) as? [String: Any] ?? [:]
    return await withCheckedContinuation { continuation in
      let isWaiting = state.withLock { state -> Bool in
        // `exited` forgets the methods of a process that's gone.
        guard state.methods[id] != nil else { return false }
        state.answers[id] = continuation
        return true
      }
      guard isWaiting else { return continuation.resume(returning: Self.notRunning) }
      send(Frame.message("call", ["id": id, "method": method, "arguments": members]))
    }
  }

  /// The engine's numbers, or nil when it doesn't answer in time.
  func numbers(within timeout: Duration) async -> EngineNumbers? {
    await withCheckedContinuation { continuation in
      let id = state.withLock { state -> Int? in
        guard state.phase == .running else { return nil }
        defer { state.next += 1 }
        state.numbers[state.next] = continuation
        return state.next
      }
      guard let id else { return continuation.resume(returning: nil) }
      send(Frame.message("numbers", ["id": id]))
      // An engine that doesn't answer in time is left out of this round.
      Task { [weak self] in
        try? await Task.sleep(for: timeout)
        self?.finishNumbers(id, nil)
      }
    }
  }

  private func finishNumbers(_ id: Int, _ numbers: EngineNumbers?) {
    state.withLock { $0.numbers.removeValue(forKey: id) }?.resume(returning: numbers)
  }

  func watch(_ events: Set<String>?, all: Bool) {
    let names = Array(events ?? []).sorted()
    state.withLock { $0.watched = (names, all) }
    send(Frame.message("watch", ["events": names, "all": all]))
  }

  /// Changed settings of the file, after the server read it again.
  func apply(_ settings: [String: Any]) { send(Frame.message("settings", ["settings": settings])) }

  func askToStop() { send(Frame.message("stop")) }

  /// Stops it the same way, after it told remote control's devices that it starts again (EngineChild).
  func askToRestart() { send(Frame.message("restart")) }

  func signal(_ signal: Int32) {
    let pid = self.pid
    if pid > 0, phase != .stopped { kill(pid, signal) }
  }

  private func send(_ frame: Data) {
    let descriptor = state.withLock { $0.toEngine }
    guard descriptor >= 0 else { return }
    writer.async { Posix.writeAll(descriptor, frame) }
  }

  // MARK: From the engine

  private func received(_ frame: Data) {
    guard let message = (try? JSONSerialization.jsonObject(with: frame)) as? [String: Any], let type = message["type"] as? String else { return }
    let id = message["id"] as? Int ?? 0
    switch type {
    case "ready":
      // Not when the reaper was quicker and the process is gone already.
      guard state.withLock({ state -> Bool in
        guard state.phase == .starting else { return false }
        state.phase = .running
        return true
      })
      else { return }
      finishReady(nil)
    case "problem":
      let text = message["message"] as? String ?? "A problem"
      log.error("User \(self.number, privacy: .public): \(text, privacy: .private)")
      if message["fatal"] as? Bool == true {
        state.withLock { $0.problem = text }
        finishReady(text)
      }
    case "answer":
      let answer = message["answer"].flatMap { try? JSONSerialization.data(withJSONObject: $0, options: [.fragmentsAllowed, .withoutEscapingSlashes]) }
      state.withLock { state -> CheckedContinuation<Data, Never>? in
        state.methods[id] = nil
        return state.answers.removeValue(forKey: id)
      }?.resume(returning: answer ?? Self.notRunning)
    case "numbers":
      // As fragments too: anything else than an object only fails to decode, rather than stopping the server.
      let numbers = message["numbers"].flatMap { try? JSONSerialization.data(withJSONObject: $0, options: [.fragmentsAllowed]) }.flatMap {
        try? JSONDecoder().decode(EngineNumbers.self, from: $0)
      }
      finishNumbers(id, numbers)
    case "event":
      guard let name = message["name"] as? String, let value = message["value"],
        let json = try? JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed, .withoutEscapingSlashes])
      else { return }
      onEvent(number, name, json)
    default: break
    }
  }

  private func exited(_ status: Int32) {
    let code = Reaper.code(status)
    let (answers, numbers, ready, toEngine, problem) = state.withLock { state in
      defer {
        state.answers = [:]
        state.methods = [:]
        state.numbers = [:]
        state.ready = nil
        state.phase = .stopped
        state.toEngine = -1
        state.pid = 0
      }
      return (state.answers, state.numbers, state.ready, state.toEngine, state.problem)
    }
    // Whatever was still on its way to the engine goes nowhere now.
    writer.async { if toEngine >= 0 { close(toEngine) } }
    for each in answers.values { each.resume(returning: Self.notRunning) }
    for each in numbers.values { each.resume(returning: nil) }
    ready?.resume(returning: problem ?? "ended with code \(code)")
    onExit(number, code)
  }
}
