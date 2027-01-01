import Foundation

/// How a connection to one peer is tried: which kinds, in which order, and when each starts.
struct ConnectionPlan: Sendable, Equatable {
  struct Attempt: Sendable, Equatable {
    var kind: PeerChannelKind
    /// After the race started. When every attempt before it failed sooner, it starts at once.
    var delay: Duration
  }

  var attempts: [Attempt]

  /// How long the second kind waits for the first, as Happy Eyeballs does (RFC 8305): about one round trip to a distant peer.
  static let offset: Duration = .milliseconds(300)
  /// With "Prefer uTP", TCP waits until uTP's `syn` had time to go a second time.
  static let patientOffset: Duration = .milliseconds(1500)
  /// uTP attempts in a row without an answer from an address, after which it's tried by TCP alone for a while.
  static let unansweredLimit = 2

  static let tcpNow = Attempt(kind: .tcp, delay: .zero)
  static let utpNow = Attempt(kind: .utp, delay: .zero)

  /// - Parameters:
  ///   - knowledge: What was learned about the address lately.
  ///   - utpAvailable: Whether a uTP connection could be made there now, as the route and the sockets allow.
  ///   - utpSeemsBlocked: Nothing answered uTP lately on this network.
  static func make(
    _ mode: PeerTransportSettings.Mode, knowledge: TransportKnowledge?, utpAvailable: Bool, utpSeemsBlocked: Bool = false
  ) -> ConnectionPlan {
    let isUnanswered = (knowledge?.utpUnanswered ?? 0) >= unansweredLimit
    switch mode {
    case .onlyTCP:
      return ConnectionPlan(attempts: [tcpNow])
    case .onlyUTP:
      return ConnectionPlan(attempts: utpAvailable ? [utpNow] : [])
    case .preferUTP:
      guard utpAvailable else { return ConnectionPlan(attempts: [tcpNow]) }
      return ConnectionPlan(attempts: [utpNow, Attempt(kind: .tcp, delay: isUnanswered || utpSeemsBlocked ? offset : patientOffset)])
    case .tcpAndUTP:
      guard utpAvailable, !isUnanswered else { return ConnectionPlan(attempts: [tcpNow]) }
      // TCP first where it won before, and for unknown peers while nothing answers uTP on this network.
      let isTCPFirst = knowledge?.worked == .tcp || (utpSeemsBlocked && knowledge?.saysUTP != true && knowledge?.worked != .utp)
      return ConnectionPlan(
        attempts: isTCPFirst ? [tcpNow, Attempt(kind: .utp, delay: offset)] : [utpNow, Attempt(kind: .tcp, delay: offset)])
    }
  }
}

/// The race between the attempts of one plan, without any clock, task or socket: the driver (`ConnectionRacer`) says what
/// happened, and it says what to do next, so that tests can play any order of events.
///
/// The first attempt starts at once and the others at their delay. One that fails while nothing else is trying lets the
/// next one start at once. The first that opens wins, and the others still trying are stopped. When all failed, so did
/// the race.
struct ConnectionRace: Sendable, Equatable {
  enum Action: Sendable, Equatable {
    case start(Int)
    /// Start this attempt after this long from the start of the race, unless something starts it before.
    case schedule(Int, Duration)
    /// Stop an attempt that's still trying.
    case cancel(Int)
    case win(Int)
    /// Every attempt failed.
    case fail
  }

  let plan: ConnectionPlan
  private(set) var startedAttempts: Set<Int> = []
  private(set) var failedAttempts: Set<Int> = []
  private(set) var winner: Int?
  private(set) var isOver = false

  init(plan: ConnectionPlan) { self.plan = plan }

  mutating func begin() -> [Action] {
    guard !isOver, startedAttempts.isEmpty else { return [] }
    guard !plan.attempts.isEmpty else {
      isOver = true
      return [.fail]
    }
    var actions: [Action] = []
    for (index, attempt) in plan.attempts.enumerated() {
      // The first never waits.
      if index == 0 || attempt.delay <= .zero {
        startedAttempts.insert(index)
        actions.append(.start(index))
      } else {
        actions.append(.schedule(index, attempt.delay))
      }
    }
    return actions
  }

  /// An attempt's time came.
  mutating func due(_ index: Int) -> [Action] {
    guard !isOver, plan.attempts.indices.contains(index), !startedAttempts.contains(index) else { return [] }
    startedAttempts.insert(index)
    return [.start(index)]
  }

  mutating func opened(_ index: Int) -> [Action] {
    guard !isOver, startedAttempts.contains(index), !failedAttempts.contains(index) else { return [] }
    isOver = true
    winner = index
    return [.win(index)] + startedAttempts.subtracting(failedAttempts).subtracting([index]).sorted().map(Action.cancel)
  }

  mutating func failed(_ index: Int) -> [Action] {
    guard !isOver, startedAttempts.contains(index), !failedAttempts.contains(index) else { return [] }
    failedAttempts.insert(index)
    if failedAttempts.count == plan.attempts.count {
      isOver = true
      return [.fail]
    }
    // Nothing is trying anymore: the next one starts now instead of at its time.
    guard startedAttempts.subtracting(failedAttempts).isEmpty, let next = plan.attempts.indices.first(where: { !startedAttempts.contains($0) })
    else { return [] }
    startedAttempts.insert(next)
    return [.start(next)]
  }

  /// Whoever asked doesn't wait anymore.
  mutating func stop() -> [Action] {
    guard !isOver else { return [] }
    isOver = true
    return startedAttempts.subtracting(failedAttempts).sorted().map(Action.cancel)
  }
}

/// Runs a `ConnectionRace` with real tasks: each attempt opens a connection of its kind, and the first that's open is
/// returned at once. Attempts that lose are stopped, and one that opens anyway closes its connection itself, so the
/// winner never waits for the others. Time comes from `sleep`, which tests replace.
enum ConnectionRacer {
  struct Winner: Sendable {
    let channel: any PeerChannel
    let kind: PeerChannelKind
  }

  /// What became of one attempt, for what's learned about the peer.
  enum Outcome: Sendable {
    case won
    case failed(any Error)
    /// Another one won, or nobody waits for the race anymore.
    case stopped
  }

  private enum Event: Sendable {
    case due(Int)
    case opened(Int, any PeerChannel)
    case failed(Int, any Error)
    case cancelled
  }

  static func run(
    _ plan: ConnectionPlan,
    sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
    open: @escaping @Sendable (PeerChannelKind) async throws -> any PeerChannel,
    observe: @escaping @Sendable (PeerChannelKind, Outcome) -> Void = { _, _ in }
  ) async throws -> Winner {
    var race = ConnectionRace(plan: plan)
    let (events, sink) = AsyncStream<Event>.makeStream()
    // Only one attempt may win: the first to take this. One that opens later closes its connection again.
    let claim = Locked<Int?>(nil)
    var attempts: [Int: Task<Void, Never>] = [:]
    var timers: [Task<Void, Never>] = []
    var errors: [Int: any Error] = [:]
    var winner: Winner?

    func perform(_ actions: [ConnectionRace.Action]) {
      for action in actions {
        switch action {
        case .start(let index):
          let kind = plan.attempts[index].kind
          attempts[index] = Task {
            do {
              let channel = try await open(kind)
              let isFirst = claim.withLock { slot -> Bool in
                guard slot == nil else { return false }
                slot = index
                return true
              }
              guard isFirst else { return channel.close() }
              sink.yield(.opened(index, channel))
            } catch {
              sink.yield(.failed(index, error))
            }
          }
        case .schedule(let index, let delay):
          timers.append(
            Task {
              guard (try? await sleep(delay)) != nil else { return }
              sink.yield(.due(index))
            })
        case .cancel(let index):
          attempts[index]?.cancel()
          observe(plan.attempts[index].kind, .stopped)
        case .win(let index):
          observe(plan.attempts[index].kind, .won)
        case .fail:
          break
        }
      }
    }

    perform(race.begin())
    if !race.isOver {
      await withTaskCancellationHandler {
        for await event in events {
          switch event {
          case .due(let index):
            perform(race.due(index))
          case .opened(let index, let channel):
            let actions = race.opened(index)
            if actions.contains(.win(index)) { winner = Winner(channel: channel, kind: plan.attempts[index].kind) } else { channel.close() }
            perform(actions)
          case .failed(let index, let error):
            errors[index] = error
            observe(plan.attempts[index].kind, .failed(error))
            perform(race.failed(index))
          case .cancelled:
            // Nothing may win anymore.
            claim.withLock { slot in if slot == nil { slot = -1 } }
            perform(race.stop())
          }
          if race.isOver { break }
        }
      } onCancel: {
        sink.yield(.cancelled)
      }
    }
    for timer in timers { timer.cancel() }
    sink.finish()
    if let winner { return winner }
    try Task.checkCancellation()
    // TCP's reason is the one people know, when it was tried.
    let tcpError = plan.attempts.indices.first { plan.attempts[$0].kind != .utp && errors[$0] != nil }.flatMap { errors[$0] }
    let anyError = plan.attempts.indices.lazy.compactMap { errors[$0] }.first
    let unsupported: any Error = NetworkRefusal.unsupported
    throw tcpError ?? anyError ?? unsupported
  }
}
