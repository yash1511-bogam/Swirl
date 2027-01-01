import CloudStorage
import Foundation
import Observation

/// What SSH servers ask while signing in, such as a one-time code, for the sheet that shows the oldest question on the
/// Mac, iPhone and iPad. The engine waits for the answer, or until the question's time is up. Android shows them through the
/// bridge's `ssh.questions` event instead.
@Observable
@MainActor
final class ShellQuestionDesk {
  static let shared = ShellQuestionDesk()

  private(set) var questions: [ShellQuestions.Question] = []
  var current: ShellQuestions.Question? { questions.first }
  /// The views that can show the sheet, the last one on top: a form that's a sheet itself covers the window under it.
  private(set) var presenters: [UUID] = []

  private init() {}

  /// The question for the view `id` to show: the oldest one, if it's on top.
  func question(for id: UUID) -> ShellQuestions.Question? { presenters.last == id ? current : nil }
  func enter(_ id: UUID) {
    presenters.append(id)
    start()
  }
  func leave(_ id: UUID) { presenters.removeAll { $0 == id } }

  /// From now on servers' questions are shown. Until then nobody is asked, and a server that asks gets the saved password at most.
  func start() {
    ShellQuestions.shared.onChange { Task { @MainActor in ShellQuestionDesk.shared.refresh() } }
    refresh()
  }

  func refresh() { questions = ShellQuestions.shared.waiting }

  func answer(_ question: ShellQuestions.Question, with answers: [String]) {
    ShellQuestions.shared.answer(question.id, with: answers)
    refresh()
  }

  func decline(_ question: ShellQuestions.Question) {
    ShellQuestions.shared.decline(question.id)
    refresh()
  }
}

/// What the connection forms of the Mac, iPhone and iPad change of an SFTP connection's SSH options.
enum SSHOptionsDraft {
  /// The server in between's saved user name, password and key aren't shown again: they start empty.
  static func hide(_ account: inout CloudAccount) {
    guard var jump = account.ssh?.jumpHost else { return }
    for field in jump.provider.fields where field.isCredential { jump[field] = "" }
    account.ssh?.jumpHost = jump
  }

  /// What would be saved: empty credentials of the server in between taken from the saved connection, and its saved key as long
  /// as it's the same server.
  static func keep(_ existing: CloudAccount?, in account: inout CloudAccount) {
    guard var jump = account.ssh?.jumpHost else { return }
    if let saved = existing?.ssh?.jumpHost {
      for field in jump.provider.fields where field.isCredential && jump[field].isEmpty { jump[field] = saved[field] }
      jump.hostKey = saved[.host] == jump[.host] && saved[.port] == jump[.port] ? saved.hostKey : nil
    }
    account.ssh?.jumpHost = jump
  }

  /// Whether the server in between has what it needs: a name, a user, and a password or key.
  static func isComplete(_ account: CloudAccount, existing: CloudAccount?) -> Bool {
    guard let jump = account.ssh?.jumpHost else { return true }
    let saved = existing?.ssh?.jumpHost
    func has(_ field: CloudField) -> Bool { !jump[field].isEmpty || saved?[field].isEmpty == false }
    return !jump[.host].isEmpty && has(.username) && (has(.password) || has(.privateKey) || jump.ssh?.deviceKey != nil)
  }

  /// "Valid until 1 March 2027", or what keeps it from being valid now.
  static func validity(of certificate: SSHCertificate) -> String {
    let now = Date.now
    if let until = certificate.validUntil, until <= now { return String(localized: "Expired on \(until.formatted(date: .long, time: .shortened))") }
    if let from = certificate.validFrom, from > now { return String(localized: "Valid from \(from.formatted(date: .long, time: .shortened))") }
    if let until = certificate.validUntil { return String(localized: "Valid until \(until.formatted(date: .long, time: .shortened))") }
    return String(localized: "Valid without end")
  }

  /// "For: alice, backup", or for anyone.
  static func principals(of certificate: SSHCertificate) -> String {
    // A value of its own, so that Android's word list finds the key (Android/tools/strings.py).
    let names = certificate.principals.joined(separator: ", ")
    return certificate.principals.isEmpty ? String(localized: "For any user name") : String(localized: "For: \(names)")
  }

  /// A comment for a new key, so the person recognizes it in the server's authorized_keys: "swirl-" and the day it was made.
  static func comment(device: String) -> String {
    let day = Date.now.formatted(.iso8601.year().month().day())
    let name = device.lowercased().filter { $0.isASCII && ($0.isLetter || $0.isNumber) }.prefix(24)
    return "swirl-\(name.isEmpty ? "device" : String(name))-\(day)"
  }
}
