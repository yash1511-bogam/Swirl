import Foundation
import Testing

@testable import ServerWeb

@Suite("Invitations for browsers")
struct WebInvitationTests {
  static let start = Date(timeIntervalSince1970: 1_767_225_600)

  @Test("A link's secret and an eight-digit code, for five minutes")
  func making() {
    var invitations = WebInvitations()
    let invitation = invitations.make(person: 2, rights: "control", name: "anna", now: Self.start)
    #expect(invitation.person == 2)
    #expect(invitation.rights == "control")
    #expect(Base64URL.decode(invitation.secret)?.count == 16)
    #expect(invitation.code.count == 8 && invitation.code.allSatisfy(\.isNumber))
    #expect(invitation.expires == Self.start.addingTimeInterval(300))
    // A new one ends the one before.
    let newer = invitations.make(person: 1, rights: "look", now: Self.start)
    #expect(invitations.open == newer)
    #expect(newer.secret != invitation.secret)
  }

  @Test("It works once, by its secret or its code, and becomes a setup for ten minutes")
  func taking() throws {
    var invitations = WebInvitations()
    let invitation = invitations.make(person: 2, rights: "manage", name: "anna's laptop", now: Self.start)
    let taken = invitations.take(secret: invitation.secret, code: nil, deviceName: "Firefox on Linux", now: Self.start.addingTimeInterval(10))
    guard case .taken(let token, let setup) = taken else {
      Issue.record("Not taken: \(taken)")
      return
    }
    #expect(setup.person == 2)
    #expect(setup.rights == "manage")
    #expect(setup.deviceName == "Firefox on Linux")
    #expect(setup.name == "anna's laptop")
    #expect(setup.totp.count == TOTP.secretLength)
    #expect(setup.expires == Self.start.addingTimeInterval(610))
    #expect(invitations.open == nil)
    #expect(invitations.take(secret: invitation.secret, code: nil, deviceName: "", now: Self.start.addingTimeInterval(11)) == .expired)
    #expect(invitations.setup(token, now: Self.start.addingTimeInterval(609)) == setup)
    #expect(invitations.setup(token, now: Self.start.addingTimeInterval(610)) == nil)
    #expect(invitations.setup("another token", now: Self.start) == nil)
    // A setup ends once its passkey or password is made.
    #expect(invitations.finish(token) == setup)
    #expect(invitations.finish(token) == nil)

    let second = invitations.make(person: 1, rights: "look", now: Self.start)
    guard case .taken = invitations.take(secret: nil, code: String(second.code.prefix(4)) + " " + String(second.code.dropFirst(4)), deviceName: "", now: Self.start)
    else {
      Issue.record("A code with a space isn't taken")
      return
    }
  }

  @Test("Three wrong codes end it, and a wrong secret counts only for its address")
  func wrong() {
    var invitations = WebInvitations()
    let invitation = invitations.make(person: 1, rights: "control", now: Self.start)
    let wrongCode = invitation.code == "00000000" ? "11111111" : "00000000"
    #expect(invitations.take(secret: "AAAAAAAAAAAAAAAAAAAAAA", code: nil, deviceName: "", now: Self.start) == .wrong)
    #expect(invitations.take(secret: "AAAAAAAAAAAAAAAAAAAAAA", code: nil, deviceName: "", now: Self.start) == .wrong)
    #expect(invitations.take(secret: "AAAAAAAAAAAAAAAAAAAAAA", code: nil, deviceName: "", now: Self.start) == .wrong)
    #expect(invitations.open != nil)
    #expect(invitations.take(secret: nil, code: wrongCode, deviceName: "", now: Self.start) == .wrong)
    #expect(invitations.take(secret: nil, code: "1234", deviceName: "", now: Self.start) == .wrong)
    #expect(invitations.open != nil)
    #expect(invitations.take(secret: nil, code: wrongCode, deviceName: "", now: Self.start) == .wrong)
    #expect(invitations.open == nil)
    #expect(invitations.take(secret: nil, code: invitation.code, deviceName: "", now: Self.start) == .expired)
  }

  @Test("After five minutes, neither works")
  func expiring() {
    var invitations = WebInvitations()
    let invitation = invitations.make(person: 1, rights: "control", now: Self.start)
    #expect(invitations.take(secret: invitation.secret, code: nil, deviceName: "", now: Self.start.addingTimeInterval(300)) == .expired)
    #expect(invitations.open == nil)
  }

  @Test("A setup's challenge for its passkey is kept with it")
  func challenge() {
    var invitations = WebInvitations()
    let invitation = invitations.make(person: 3, rights: "control", now: Self.start)
    guard case .taken(let token, var setup) = invitations.take(secret: invitation.secret, code: nil, deviceName: "", now: Self.start) else {
      Issue.record("Not taken")
      return
    }
    setup.challenge = Data(repeating: 9, count: 32)
    setup.challengeHost = "nas.local:7444"
    invitations.update(token, setup)
    #expect(invitations.setup(token, now: Self.start)?.challenge == Data(repeating: 9, count: 32))
    // A token that isn't one stays nothing.
    invitations.update("another token", setup)
    #expect(invitations.setup("another token", now: Self.start) == nil)
  }

  @Test("Typed codes: spaces and dashes left out, digits of any script, exactly eight")
  func digits() {
    #expect(WebInvitations.digits("1234 5678") == "12345678")
    #expect(WebInvitations.digits(" 1234-5678 ") == "12345678")
    #expect(WebInvitations.digits("١٢٣٤٥٦٧٨") == "12345678")
    for typed in ["", "1234567", "123456789", "1234 567a", "12345678\u{0}", String(repeating: "1", count: 100)] {
      #expect(WebInvitations.digits(typed) == nil)
    }
  }
}

@Suite("Challenges of passkey sign-ins")
struct WebChallengeTests {
  static let start = Date(timeIntervalSince1970: 1_767_225_600)

  @Test("32 random bytes, each working once and for two minutes")
  func challenges() {
    var challenges = WebChallenges()
    let first = challenges.make(now: Self.start), second = challenges.make(now: Self.start)
    #expect(first.count == 32 && first != second)
    #expect(challenges.take(first, now: Self.start.addingTimeInterval(119)) == true)
    #expect(challenges.take(first, now: Self.start.addingTimeInterval(119)) == false)
    #expect(challenges.take(second, now: Self.start.addingTimeInterval(120)) == false)
    #expect(challenges.take(Data(repeating: 0, count: 32), now: Self.start) == false)
    #expect(challenges.take(Data(), now: Self.start) == false)
  }

  @Test("Asking for many keeps only the newest")
  func many() {
    var challenges = WebChallenges()
    let oldest = challenges.make(now: Self.start)
    for index in 0..<1_100 { _ = challenges.make(now: Self.start.addingTimeInterval(Double(index) / 1_000)) }
    #expect(challenges.count == 1_024)
    #expect(challenges.take(oldest, now: Self.start.addingTimeInterval(2)) == false)
  }
}

@Suite("Growing waits after failed tries")
struct WebWaitTests {
  static let start = Date(timeIntervalSince1970: 1_767_225_600)

  @Test("1, 2, 4 … seconds, at most 15 minutes")
  func growing() {
    var waits = WebWaits()
    #expect(waits.waiting("address 192.168.1.9", now: Self.start) == nil)
    var now = Self.start
    for expected: TimeInterval in [1, 2, 4, 8, 16, 32, 64, 128, 256, 512, 900, 900, 900] {
      waits.failed("address 192.168.1.9", now: now)
      #expect(waits.waiting("address 192.168.1.9", now: now) == expected)
      now = now.addingTimeInterval(expected)
      #expect(waits.waiting("address 192.168.1.9", now: now) == nil)
    }
    #expect(waits.waiting("name anna", now: now) == nil)
  }

  @Test("Retry-After is the longest wait in whole seconds")
  func retryAfter() {
    var waits = WebWaits()
    waits.failed("address a", now: Self.start)
    waits.failed("name anna", now: Self.start)
    waits.failed("name anna", now: Self.start)
    #expect(waits.retryAfter(["address a", "name anna"], now: Self.start) == 2)
    #expect(waits.retryAfter(["address a", "name anna"], now: Self.start.addingTimeInterval(1.5)) == 1)
    #expect(waits.retryAfter(["address a", "name anna"], now: Self.start.addingTimeInterval(2)) == nil)
    #expect(waits.retryAfter([], now: Self.start) == nil)
  }

  @Test("Success forgets them, and so does an hour without failures")
  func forgetting() {
    var waits = WebWaits()
    for _ in 0..<5 { waits.failed("address a", now: Self.start) }
    waits.succeeded("address a")
    waits.failed("address a", now: Self.start)
    #expect(waits.waiting("address a", now: Self.start) == 1)
    for _ in 0..<5 { waits.failed("address b", now: Self.start) }
    let later = Self.start.addingTimeInterval(3_601)
    waits.failed("address b", now: later)
    #expect(waits.waiting("address b", now: later) == 1)
  }

  @Test("Very many addresses can't make the list grow without end")
  func capacity() {
    var waits = WebWaits()
    for index in 0..<10_000 { waits.failed("address \(index)", now: Self.start.addingTimeInterval(Double(index))) }
    #expect(waits.waiting("address 9999", now: Self.start.addingTimeInterval(9_999)) == 1)
  }
}

@Suite("Names and passwords of sign-ins")
struct WebNameTests {
  @Test("Names are compared without their case and the spaces around them")
  func keys() {
    #expect(WebNames.key("  Anna ") == "anna")
    #expect(WebNames.key("ANNA") == WebNames.key("anna"))
    #expect(WebNames.key("Ren\u{E9}") == WebNames.key("Rene\u{301}"))
  }

  @Test("What a name may be")
  func valid() {
    #expect(WebNames.isValid("anna"))
    #expect(WebNames.isValid("Anna’s laptop"))
    #expect(WebNames.isValid(String(repeating: "a", count: 64)))
    for name in ["", "   ", String(repeating: "a", count: 65), "a\u{0}b", "a\nb", "tab\there"] { #expect(!WebNames.isValid(name)) }
  }

  @Test("A suggestion that no sign-in has")
  func suggestions() {
    #expect(WebNames.suggestion(for: "anna", taken: []) == "anna")
    #expect(WebNames.suggestion(for: "anna", taken: ["anna"]) == "anna-2")
    #expect(WebNames.suggestion(for: "Anna", taken: ["anna", "anna-2"]) == "Anna-3")
    #expect(WebNames.suggestion(for: "", taken: []) == "web")
  }

  @Test("Passwords of at least 10 characters, and at most 1 KB")
  func passwords() {
    #expect(!WebPasswords.isAcceptable("123456789"))
    #expect(WebPasswords.isAcceptable("1234567890"))
    #expect(WebPasswords.isAcceptable(String(repeating: "ü", count: 10)))
    #expect(!WebPasswords.isAcceptable(String(repeating: "a", count: 1_025)))
  }

  @Test("Random digits and comparing without saying where")
  func random() {
    #expect(WebRandom.digits(8).count == 8)
    #expect(WebRandom.bytes(16).count == 16)
    #expect(WebRandom.isEqual([1, 2, 3], [1, 2, 3]))
    #expect(!WebRandom.isEqual([1, 2, 3], [1, 2, 4]))
    #expect(!WebRandom.isEqual([1, 2], [1, 2, 3]))
  }
}
