import Foundation
import Synchronization

/// What SSH servers ask while someone signs in (keyboard-interactive, RFC 4256), such as a one-time code, until the person
/// answers. The apps show the first waiting question: the Mac, iPhone and iPad in a sheet, Android through the bridge's
/// `ssh.questions` event. A server's words are its own, so the apps show them below the server's name, as what it asks.
public final class ShellQuestions: Sendable {
  public static let shared = ShellQuestions()

  public struct Prompt: Sendable, Hashable {
    public let text: String
    /// Whether what's typed may be seen, such as for a user name. Codes and passwords aren't.
    public let isShown: Bool
  }

  public struct Question: Sendable, Identifiable, Hashable {
    public let id: UUID
    /// The server that asks, as the person typed its name.
    public let server: String
    /// The server's own title for its questions, which may be empty.
    public let title: String
    /// What the server says about them, which may be empty.
    public let instruction: String
    public let prompts: [Prompt]

    /// - Parameters: What the server sent, which is cut to a sensible length and cleared of what could change how the rest
    ///   looks: control characters, and the marks that turn the direction of text.
    init(server: String, title: String, instruction: String, prompts: [Prompt]) {
      id = UUID()
      self.server = server
      self.title = Self.clean(title, 128, keepsLines: false)
      self.instruction = Self.clean(instruction, 1_024, keepsLines: true)
      self.prompts = prompts.map { Prompt(text: Self.clean($0.text, 256, keepsLines: false), isShown: $0.isShown) }
    }

    static func clean(_ text: String, _ most: Int, keepsLines: Bool) -> String {
      let kept = text.unicodeScalars.filter { scalar in
        if keepsLines, scalar == "\n" { return true }
        if scalar.properties.generalCategory == .control || scalar.properties.generalCategory == .format { return false }
        return !(0x202A...0x202E).contains(scalar.value) && !(0x2066...0x2069).contains(scalar.value)
      }
      let result = String(String.UnicodeScalarView(kept)).trimmingCharacters(in: .whitespacesAndNewlines)
      return result.count > most ? String(result.prefix(most)) + "…" : result
    }
  }

  private struct State {
    var waiting: [Question] = []
    var onChange: (@Sendable () -> Void)?
  }
  private let state = Mutex(State())
  private let answers = Waiting<[String]>()
  /// Stands in for the person, in tests.
  private let automatic: (@Sendable (Question) async -> [String]?)?

  init(answering automatic: (@Sendable (Question) async -> [String]?)? = nil) { self.automatic = automatic }

  /// What waits for an answer, the oldest first.
  public var waiting: [Question] { state.withLock { $0.waiting } }

  /// Called whenever a question comes or goes. Setting it says that the app shows them: without it, nobody is asked.
  public func onChange(_ handler: @escaping @Sendable () -> Void) { state.withLock { $0.onChange = handler } }

  /// The person's answers, one for each prompt, in their order.
  public func answer(_ id: UUID, with answers: [String]) {
    guard let question = waiting.first(where: { $0.id == id }), answers.count == question.prompts.count, answers.allSatisfy({ $0.utf8.count <= 4_096 }) else { return }
    self.answers.finish(id, answers)
  }

  /// The person doesn't want to answer, so signing in ends.
  public func decline(_ id: UUID) { answers.finish(id, nil) }

  /// Whether someone could answer.
  var canAsk: Bool { automatic != nil || state.withLock { $0.onChange != nil } }

  /// Waits for the person's answers, or nil after `limit`, when they decline, or when the task is cancelled.
  func ask(_ question: Question, within limit: Duration) async -> [String]? {
    if let automatic { return await automatic(question) }
    let handler = state.withLock { state in
      state.waiting.append(question)
      return state.onChange
    }
    let given = await answers.wait(question.id, within: limit) { handler?() }
    let after = state.withLock { state in
      state.waiting.removeAll { $0.id == question.id }
      return state.onChange
    }
    after?()
    return given
  }

  /// Whether a prompt asks for the password, which SSH programs answer with the one they have: in the words of the languages
  /// Swirl speaks, and a few more that servers use.
  static func asksForPassword(_ prompt: String) -> Bool {
    let words = [
      "password", "passphrase", "passwort", "kennwort", "contraseña", "mot de passe", "senha", "palavra-passe", "parola", "пароль", "密码", "密碼",
      "パスワード", "비밀번호", "पासवर्ड", "wachtwoord", "hasło", "lösenord",
    ]
    let text = prompt.lowercased()
    return words.contains { text.contains($0) }
  }
}

/// Answers that come later from elsewhere, each awaited by one task, with a time limit.
final class Waiting<Answer: Sendable>: Sendable {
  private struct Early { let answer: Answer? }
  private struct State {
    var waiting: [UUID: CheckedContinuation<Answer?, Never>] = [:]
    /// Answers, or ends, that came before anyone waited for them.
    var early: [UUID: Early] = [:]
  }
  private let state = Mutex(State())

  /// Waits for the answer to `id`, or nil after `limit` or once the task is cancelled.
  /// - Parameter start: Asks, once the answer can be taken.
  func wait(_ id: UUID, within limit: Duration, start: @Sendable () -> Void) async -> Answer? {
    let timer = Task { [weak self] in
      guard (try? await Task.sleep(for: limit)) != nil else { return }
      self?.finish(id, nil)
    }
    defer { timer.cancel() }
    return await withTaskCancellationHandler {
      await withCheckedContinuation { continuation in
        let early = state.withLock { state -> Early? in
          if let early = state.early.removeValue(forKey: id) { return early }
          state.waiting[id] = continuation
          return nil
        }
        if let early { return continuation.resume(returning: early.answer) }
        start()
      }
    } onCancel: {
      finish(id, nil)
    }
  }

  func finish(_ id: UUID, _ answer: Answer?) {
    let continuation = state.withLock { state -> CheckedContinuation<Answer?, Never>? in
      guard let continuation = state.waiting.removeValue(forKey: id) else {
        // An answer for nobody yet: kept for a moment, for the one that's about to wait. Only a few are, so this can't grow.
        if state.early.count < 64 { state.early[id] = Early(answer: answer) }
        return nil
      }
      return continuation
    }
    continuation?.resume(returning: answer)
  }
}

/// How long opening a connection may take: 40 seconds of its own, without the time a person needs to answer the server or to
/// confirm a key, and without the server in between, which has its own.
final class OpeningLimit: Sendable {
  private struct State {
    var left: Duration
    var paused = 0
  }
  private let state: Mutex<State>

  init(_ limit: Duration = .seconds(40)) { state = Mutex(State(left: limit)) }

  func pause() { state.withLock { $0.paused += 1 } }
  func resume() { state.withLock { $0.paused -= 1 } }

  /// Waits until the time is up, counting only while nobody is asked. False if the task was cancelled first.
  func run() async -> Bool {
    let step = Duration.milliseconds(250)
    while true {
      guard (try? await Task.sleep(for: step)) != nil else { return false }
      let isOver = state.withLock { state in
        if state.paused <= 0 { state.left -= step }
        return state.left <= .zero
      }
      if isOver { return true }
    }
  }
}

/// Server keys the person said yes to in the last quarter of an hour. A connection through another server has two keys to
/// say yes to, one after the other, and the first one counts while the second waits.
final class ServerKeyConsent: Sendable {
  static let shared = ServerKeyConsent()
  private struct Entry {
    let lines: String
    let until: ContinuousClock.Instant
  }
  private let entries = Mutex<[String: Entry]>([:])

  private static func name(_ host: String, _ port: UInt16) -> String { "\(host.lowercased()):\(port)" }

  func remember(_ lines: String, host: String, port: UInt16) {
    entries.withLock { entries in
      let now = ContinuousClock.now
      entries = entries.filter { $0.value.until > now }
      if entries.count < 32 { entries[Self.name(host, port)] = Entry(lines: lines, until: now + .seconds(900)) }
    }
  }

  func lines(host: String, port: UInt16) -> String? {
    entries.withLock { entries -> String? in
      guard let entry = entries[Self.name(host, port)], entry.until > .now else { return nil }
      return entry.lines
    }
  }

  /// As if nobody had said yes to this server.
  func forget(host: String, port: UInt16) { entries.withLock { $0[Self.name(host, port)] = nil } }
}
