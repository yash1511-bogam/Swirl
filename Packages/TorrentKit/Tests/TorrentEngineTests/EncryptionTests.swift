import Foundation
import Synchronization
import Testing
import TorrentCore
@testable import TorrentEngine

/// Encryption between peers: what a stranger who starts a handshake and never finishes costs, the limits on what it may
/// send, the keys that are refused, the budget for Diffie-Hellman steps, and the arithmetic against an independent one.
@Suite("Encryption between peers")
struct EncryptionTests {
  static let skey = Data(repeating: 0x5A, count: 20)
  static let table = [Script.sha1(Data("req2".utf8), skey): skey]
  /// Long enough for a busy machine to reach each step first, short enough for the tests that wait for it to pass.
  static let shortDeadline: Duration = .seconds(2)

  // MARK: Keys

  @Test func keysAreFreshAndFullSize() {
    let (privateKey, publicKey) = MSE.keyPair()
    #expect(privateKey.count == 20)
    #expect(privateKey.first.map { $0 & 0x80 != 0 } == true)
    #expect(publicKey.count == 96)
    #expect(publicKey == MSE.modulus.power(Data([2]), privateKey))
    #expect(MSE.isUsable(publicKey: publicKey))
    #expect(MSE.keyPair().privateKey != privateKey)
  }

  static let prime = ReferenceNumber(bigEndian: MSE.prime)
  static let unusableKeys: [Data] = [
    Data(count: 96), ReferenceNumber(1).bigEndian(count: 96), (Self.prime - ReferenceNumber(1)).bigEndian(count: 96), MSE.prime,
    (Self.prime + ReferenceNumber(1)).bigEndian(count: 96), Data(repeating: 0xFF, count: 96),
  ]

  @Test func onlyKeysOfTheGroupAreUsed() {
    for key in Self.unusableKeys { #expect(!MSE.isUsable(publicKey: key), "\(key.hexString)") }
    #expect(!MSE.isUsable(publicKey: Data(repeating: 7, count: 95)))
    #expect(!MSE.isUsable(publicKey: Data(repeating: 7, count: 97)))
    #expect(MSE.isUsable(publicKey: ReferenceNumber(2).bigEndian(count: 96)))
    #expect(MSE.isUsable(publicKey: (Self.prime - ReferenceNumber(2)).bigEndian(count: 96)))
  }

  @Test(arguments: EncryptionTests.unusableKeys) func aStrangerWithAnUnusableKeyGetsNothing(_ key: Data) async {
    let line = StrangerLine()
    let budget = HandshakeBudget()
    let engine = Task {
      try await MSE.respond(channel: line, firstBytes: Data(), allowPlaintext: true, budget: budget) { _ in Self.skey }
    }
    line.feed(key)
    #expect(await Self.failure(of: engine) == .badKey)
    // Refused before anything was computed or sent.
    #expect(line.sentByEngine == 0)
    #expect(budget.counts.admitted == 0)
    #expect(line.isClosed)
  }

  @Test(arguments: EncryptionTests.unusableKeys) func anAnswerWithAnUnusableKeyIsRefused(_ key: Data) async {
    let line = StrangerLine()
    let engine = Task { try await MSE.initiate(channel: line, skey: Self.skey, initialPayload: Data(), allowPlaintext: true) }
    #expect(await line.read(exactly: 96) != nil)
    line.feed(key)
    #expect(await Self.failure(of: engine) == .badKey)
    // Only its own key and padding went out: no hashes for a secret that anyone could know.
    #expect(line.sentByEngine <= 96 + MSE.paddingSent.upperBound)
  }

  // MARK: Strangers who stop

  enum Stop: String, CaseIterable, CustomTestStringConvertible {
    case silent, partOfKey, afterKey, afterPadding, afterHash, afterProof, afterConstant
    var testDescription: String { rawValue }
  }

  /// A stranger stops at each step of its handshake, and the engine lets it go at the deadline. It has read no more than the
  /// step allows, which is all it holds, and sent no more than its own key and padding.
  @Test(arguments: EncryptionTests.Stop.allCases) func aStrangerWhoStopsCostsLittle(_ stop: Stop) async {
    let line = StrangerLine()
    let engine = Task {
      try await MSE.respond(channel: line, firstBytes: Data(), allowPlaintext: false, deadline: Self.shortDeadline) { Self.find($0) }
    }
    await Script.start(on: line, skey: Self.skey, stoppingAt: stop)
    #expect(await Self.failure(of: engine) == .tooSlow)
    // At most what the step brings: part of a key is left where it is, as the engine waits for all of it.
    let read: [Stop: Int] = [
      .silent: 0, .partOfKey: 0, .afterKey: 96, .afterPadding: 96 + 512, .afterHash: 96 + 100 + 20, .afterProof: 96 + 100 + 40,
      .afterConstant: 96 + 100 + 48,
    ]
    #expect(line.takenByEngine <= read[stop] ?? 0)
    #expect(line.sentByEngine <= (stop == .silent || stop == .partOfKey ? 0 : 96 + MSE.paddingSent.upperBound))
    #expect(line.isClosed)
  }

  @Test func endlessPaddingEndsAtTheWindow() async {
    let line = StrangerLine()
    let engine = Task { try await MSE.respond(channel: line, firstBytes: Data(), allowPlaintext: false) { Self.find($0) } }
    line.feed(Script.publicKey + Data(repeating: 0, count: 8_192))
    #expect(await Self.failure(of: engine) == .noSync)
    #expect(line.takenByEngine <= 96 + MSE.requestWindow)

    let answering = StrangerLine()
    let starting = Task { try await MSE.initiate(channel: answering, skey: Self.skey, initialPayload: Data(), allowPlaintext: false) }
    #expect(await answering.read(exactly: 96) != nil)
    answering.feed(Script.publicKey + Data(repeating: 0, count: 8_192))
    #expect(await Self.failure(of: starting) == .noSync)
    #expect(answering.takenByEngine <= 96 + MSE.answerWindow)
  }

  // MARK: Limits on what strangers send

  @Test func paddingAndPayloadAreTakenUpToTheirLimits() async throws {
    let payload = Data((0..<MSE.maxInitialPayload).map { UInt8($0 % 251) })
    let (transport, found) = try await Self.answer(padA: 512, padC: 512, payload: payload, trailing: Data("after".utf8))
    #expect(found == Self.skey)
    #expect(transport.isEncrypted)
    #expect(try await transport.read(exactly: payload.count) == payload)
    #expect(try await transport.read(exactly: 5) == Data("after".utf8))
  }

  @Test func paddingOrPayloadBeyondTheLimitsIsRefused() async {
    await #expect(throws: MSE.Failure.noSync) { _ = try await Self.answer(padA: 513) }
    await #expect(throws: MSE.Failure.tooLong) { _ = try await Self.answer(padC: 513) }
    await #expect(throws: MSE.Failure.tooLong) { _ = try await Self.answer(payload: Data(count: MSE.maxInitialPayload + 1)) }
  }

  @Test func aWrongTorrentConstantOrMethodIsRefused() async throws {
    await #expect(throws: MSE.Failure.unknownTorrent) { _ = try await Self.answer(skey: Data(repeating: 0x33, count: 20)) }
    await #expect(throws: MSE.Failure.badConstant) { _ = try await Self.answer(constant: Data([0, 0, 0, 0, 0, 0, 0, 1])) }
    await #expect(throws: MSE.Failure.noCommonMethod) { _ = try await Self.answer(provide: 0x01, allowPlaintext: false) }
    await #expect(throws: MSE.Failure.noCommonMethod) { _ = try await Self.answer(provide: 0) }
    let (plain, _) = try await Self.answer(provide: 0x01, allowPlaintext: true)
    #expect(!plain.isEncrypted)
  }

  @Test func theAnswerIsTakenUpToItsLimits() async throws {
    let transport = try await Self.start(padB: 512, padD: 512, select: 0x02, trailing: Data("after".utf8))
    #expect(transport.isEncrypted)
    #expect(try await transport.read(exactly: 5) == Data("after".utf8))
    await #expect(throws: MSE.Failure.noSync) { _ = try await Self.start(padB: 513) }
    await #expect(throws: MSE.Failure.tooLong) { _ = try await Self.start(padD: 513) }
    await #expect(throws: MSE.Failure.noCommonMethod) { _ = try await Self.start(select: 0x01, allowPlaintext: false) }
    await #expect(throws: MSE.Failure.noCommonMethod) { _ = try await Self.start(select: 0x03) }
    let plain = try await Self.start(select: 0x01, allowPlaintext: true)
    #expect(!plain.isEncrypted)
  }

  // MARK: The budget

  @Test func strangersLeaveTheLastTokensToOwnConnections() async {
    let clock = BudgetClock()
    var limits = HandshakeBudget.Limits()
    limits.perSecond = 1
    limits.burst = 6
    limits.reserved = 2
    let budget = HandshakeBudget(limits: limits, clock: { clock.now }, sleep: { clock.advance($0) })
    let admitted = (1...10).filter { budget.admitIncoming(from: "198.51.100.\($0)") }
    #expect(admitted.count == 4)
    #expect(await budget.admitOutgoing())
    #expect(await budget.admitOutgoing())
    // The bucket is empty: the next one waits a second for a token, and a stranger finds none even then.
    let before = clock.now
    #expect(await budget.admitOutgoing())
    #expect(clock.now - before >= .seconds(1))
    #expect(!budget.admitIncoming(from: "198.51.100.200"))
    #expect(budget.counts.admitted == 7)
    #expect(budget.counts.refused == 7)
  }

  @Test func ownConnectionsWaitOnlyAMoment() async {
    let clock = BudgetClock()
    var limits = HandshakeBudget.Limits()
    limits.perSecond = 1
    limits.burst = 1
    limits.reserved = 0
    limits.longestWait = .milliseconds(500)
    let budget = HandshakeBudget(limits: limits, clock: { clock.now }, sleep: { clock.advance($0) })
    #expect(await budget.admitOutgoing())
    let before = clock.now
    #expect(!(await budget.admitOutgoing()))
    #expect(clock.now - before <= .milliseconds(502))

    // Without a token nothing is sent, and the connection is still there to go on without encryption.
    limits.burst = 0
    limits.longestWait = .zero
    let empty = HandshakeBudget(limits: limits, clock: { clock.now }, sleep: { clock.advance($0) })
    let line = StrangerLine()
    await #expect(throws: MSE.Failure.busy) {
      _ = try await MSE.initiate(channel: line, skey: Self.skey, initialPayload: Data(), allowPlaintext: true, budget: empty)
    }
    #expect(line.sentByEngine == 0)
    #expect(!line.isClosed)
  }

  @Test func eachStrangerHasABucketOfItsOwn() {
    let clock = BudgetClock()
    var limits = HandshakeBudget.Limits()
    limits.burst = 1_000
    limits.reserved = 0
    limits.perAddress = 3
    limits.addressRefill = .seconds(10)
    let budget = HandshakeBudget(limits: limits, clock: { clock.now })
    #expect((0..<4).map { _ in budget.admitIncoming(from: "203.0.113.5") } == [true, true, true, false])
    #expect(budget.admitIncoming(from: "203.0.113.6"))
    // One IPv6 /64 is one computer.
    #expect((0..<3).allSatisfy { budget.admitIncoming(from: "2001:db8:1:2::\($0 + 1)") })
    #expect(!budget.admitIncoming(from: "2001:db8:1:2::ffff"))
    #expect(budget.admitIncoming(from: "[2001:db8:1:3::1]"))
    clock.advance(.seconds(10))
    #expect(budget.admitIncoming(from: "203.0.113.5"))
    #expect(!budget.admitIncoming(from: "203.0.113.5"))
  }

  @Test func thisDeviceAndTheLocalNetworkOnlyCountInTheSharedBucket() {
    let clock = BudgetClock()
    var limits = HandshakeBudget.Limits()
    limits.perSecond = 1
    limits.burst = 20
    limits.reserved = 0
    limits.perAddress = 2
    let budget = HandshakeBudget(limits: limits, clock: { clock.now })
    #expect((0..<10).allSatisfy { _ in budget.admitIncoming(from: "127.0.0.1") })
    #expect((0..<5).allSatisfy { _ in budget.admitIncoming(from: "192.168.1.20") })
    #expect((0..<5).allSatisfy { _ in budget.admitIncoming(from: "::1") })
    #expect(!budget.admitIncoming(from: "127.0.0.1"))
    #expect(budget.rememberedAddresses == 0)
  }

  @Test func theBudgetRemembersFewAddresses() {
    let clock = BudgetClock()
    var limits = HandshakeBudget.Limits()
    limits.burst = 10_000
    limits.reserved = 0
    limits.perAddress = 1
    limits.addresses = 16
    let budget = HandshakeBudget(limits: limits, clock: { clock.now })
    for index in 0..<1_000 {
      clock.advance(.milliseconds(1))
      #expect(budget.admitIncoming(from: "2001:db8:\(String(index, radix: 16))::1"))
    }
    #expect(budget.rememberedAddresses <= 16)
    // The newest are kept, with their empty buckets.
    #expect(!budget.admitIncoming(from: "2001:db8:3e7::1"))
  }

  /// A thousand strangers send a key each and stop: a few Diffie-Hellman steps are computed, the others are let go at once
  /// without a byte, and each one has its connection closed.
  @Test func aThousandStrangersCostAFewSteps() async {
    let clock = BudgetClock()
    var limits = HandshakeBudget.Limits()
    limits.burst = 8
    limits.reserved = 2
    let budget = HandshakeBudget(limits: limits, clock: { clock.now })
    let lines = (0..<1_000).map { StrangerLine(host: "2001:db8:\(String($0, radix: 16))::7") }
    let failures = await withTaskGroup(of: MSE.Failure?.self) { group in
      for line in lines {
        group.addTask {
          let engine = Task {
            try await MSE.respond(channel: line, firstBytes: Data(), allowPlaintext: false, budget: budget, deadline: Self.shortDeadline) {
              Self.find($0)
            }
          }
          line.feed(Script.publicKey)
          return await Self.failure(of: engine)
        }
      }
      var all: [MSE.Failure?] = []
      for await failure in group { all.append(failure) }
      return all
    }
    #expect(failures.count(where: { $0 == .tooSlow }) == 6)
    #expect(failures.count(where: { $0 == .busy }) == 994)
    #expect(budget.counts.admitted == 6)
    #expect(budget.counts.refused == 994)
    #expect(lines.reduce(0) { $0 + $1.sentByEngine } <= 6 * (96 + MSE.paddingSent.upperBound))
    #expect(lines.allSatisfy { $0.isClosed && $0.takenByEngine <= 96 })
  }

  // MARK: Comparisons

  @Test func secretsAreComparedWithoutEndingEarly() {
    #expect(ConstantTime.equal(Data([1, 2, 3]), Data([1, 2, 3])))
    #expect(!ConstantTime.equal(Data([1, 2, 3]), Data([1, 2, 4])))
    #expect(!ConstantTime.equal(Data([9, 2, 3]), Data([1, 2, 3])))
    #expect(!ConstantTime.equal(Data([1, 2]), Data([1, 2, 3])))
    #expect(ConstantTime.equal(Data([0, 1, 2, 3]).dropFirst(), Data([1, 2, 3])))

    var table: [Data: Data] = [:]
    for index in 0..<200 {
      let skey = Data(repeating: UInt8(index), count: 20)
      table[Script.sha1(Data("req2".utf8), skey)] = skey
    }
    let wanted = Data(repeating: 137, count: 20)
    #expect(MSE.torrent(provenBy: Script.sha1(Data("req2".utf8), wanted), among: table) == wanted)
    #expect(MSE.torrent(provenBy: Data(repeating: 1, count: 20), among: table) == nil)
    #expect(MSE.torrent(provenBy: Data(repeating: 1, count: 19), among: table) == nil)
    #expect(MSE.torrent(provenBy: Data(repeating: 1, count: 20), among: [:]) == nil)
  }

  // MARK: Known answers

  @Test func rc4KnownAnswers() {
    let vectors = [
      ("Key", "Plaintext", "bbf316e8d940af0ad3"), ("Wiki", "pedia", "1021bf0420"), ("Secret", "Attack at dawn", "45a01f645fc35b383552544b9bf5"),
    ]
    for (key, plain, cipher) in vectors {
      var rc4 = RC4(key: Data(key.utf8))
      let enciphered = rc4.process(Data(plain.utf8))
      #expect(enciphered.hexString == cipher)
    }
    // Throwing away 1024 bytes is enciphering them and dropping them, and the stream goes on across calls.
    var discarding = RC4(key: Data("keyA".utf8))
    discarding.discard(1024)
    var whole = RC4(key: Data("keyA".utf8))
    let message = Data((0..<300).map { UInt8($0 % 256) })
    let expected = Data(whole.process(Data(count: 1024) + message).dropFirst(1024))
    let first = discarding.process(message.prefix(100))
    let rest = discarding.process(message.dropFirst(100))
    #expect(first + rest == expected)
  }

  /// RFC 2409's first group: 768 bits like MSE's prime, which is 591,204 above it. It's a safe prime with p ≡ 7 (mod 8), so
  /// Fermat's and Euler's theorems give answers that are known without computing them: 2^(p−1) = 1, and 2 is a square, so
  /// 2^((p−1)/2) = 1 too, while (p−1)^((p−1)/2) = p − 1.
  @Test func diffieHellmanArithmeticHasTheAnswersTheoryGives() {
    let p = Self.prime - ReferenceNumber(591_204)
    let modulus = MontgomeryModulus(modulus: p.bigEndian(count: 96))
    let minusOne = p - ReferenceNumber(1)
    let half = minusOne.quotientAndRemainder(dividingBy: ReferenceNumber(2)).quotient
    let one = ReferenceNumber(1).bigEndian(count: 96)
    #expect(modulus.power(Data([2]), minusOne.bigEndian(count: 96)) == one)
    #expect(modulus.power(Data([3]), minusOne.bigEndian(count: 96)) == one)
    #expect(modulus.power(Data([2]), half.bigEndian(count: 96)) == one)
    #expect(modulus.power(minusOne.bigEndian(count: 96), half.bigEndian(count: 96)) == minusOne.bigEndian(count: 96))
    #expect(modulus.power(minusOne.bigEndian(count: 96), Data([2])) == one)
    // Mersenne primes, at other widths.
    for bits in [61, 89, 107, 127, 521, 607] {
      let mersenne = ReferenceNumber.allOnes(bits)
      let size = (bits + 31) / 32 * 4
      let small = MontgomeryModulus(modulus: mersenne.bigEndian(count: size))
      #expect(small.power(Data([3]), (mersenne - ReferenceNumber(1)).bigEndian(count: size)) == ReferenceNumber(1).bigEndian(count: size), "2^\(bits) − 1")
    }
    // Both sides of MSE agree, and a power of 2 that's still below the prime comes out as itself.
    let a = MSE.keyPair(), b = MSE.keyPair()
    #expect(MSE.modulus.power(b.publicKey, a.privateKey) == MSE.modulus.power(a.publicKey, b.privateKey))
    #expect(MSE.modulus.power(Data([2]), Data([1, 0])) == ReferenceNumber(1).shifted(by: 256).bigEndian(count: 96))
  }

  @Test func powersAtTheEdges() {
    let p = MSE.prime
    let modulus = MSE.modulus
    let zero = Data(count: 96), one = ReferenceNumber(1).bigEndian(count: 96)
    #expect(modulus.power(Data([7]), Data()) == one)
    #expect(modulus.power(Data([7]), Data([0, 0])) == one)
    #expect(modulus.power(zero, Data([5])) == zero)
    #expect(modulus.power(one, Data(repeating: 0xFF, count: 20)) == one)
    #expect(modulus.power(Data([9]), Data([1])) == ReferenceNumber(9).bigEndian(count: 96))
    // A base of p or more is reduced on the way in.
    #expect(modulus.power(p, Data([1])) == zero)
    #expect(modulus.power((Self.prime + ReferenceNumber(1)).bigEndian(count: 96), Data([3])) == one)
    let top = ReferenceNumber(bigEndian: Data(repeating: 0xFF, count: 96))
    #expect(modulus.power(top.bigEndian(count: 96), Data([1])) == (top % Self.prime).bigEndian(count: 96))
  }

  // MARK: Against schoolbook arithmetic

  /// Montgomery's products and powers, for moduli of every width up to MSE's, also with zeros at the top, against
  /// `ReferenceNumber`. The inputs come from a fixed seed, so every run checks the same ones; the attack tests' `montgomery`
  /// entrance checks millions more every night.
  @Test func montgomeryAgreesWithSchoolbookArithmetic() {
    var random = SplitMix(seed: 0x5EED_4D53)
    var problems: [String] = []
    func note(_ problem: String) { if problems.count < 5 { problems.append(problem) } }
    for round in 0..<96 {
      let width = 1 + round
      var raw = [UInt8](Self.bytes(width, &random))
      // Every eighth with zeros at the top, which gives Montgomery a limb of zero there.
      if round % 8 == 7, width > 4 { for index in 0..<(width / 3) { raw[index] = 0 } }
      raw[width - 1] |= 3
      let n = ReferenceNumber(bigEndian: Data(raw))
      let montgomery = MontgomeryModulus(modulus: Data(raw))
      let size = montgomery.limbs * 4
      let edges = [ReferenceNumber(digits: []), ReferenceNumber(1), n - ReferenceNumber(1)]
      var values = edges
      for _ in 0..<150 { values.append(ReferenceNumber(bigEndian: Self.bytes(width, &random)) % n) }
      for (index, a) in values.enumerated() {
        let b = index < edges.count ? edges[(index + 1) % edges.count] : values[(index * 7 + 3) % values.count]
        let product = ReferenceNumber(bigEndian: montgomery.product(a.bigEndian(count: size), b.bigEndian(count: size)))
        if product != a * b % n { note("\(a) · \(b) mod \(n) = \(product)") }
      }
      for index in 0..<4 {
        let base = index == 0 ? n : ReferenceNumber(bigEndian: Self.bytes(size, &random))
        let length = Int(random.next() % 9)
        let exponent = Self.bytes(length, &random)
        let power = ReferenceNumber(bigEndian: montgomery.power(base.bigEndian(count: size), exponent))
        let expected = base.power(ReferenceNumber(bigEndian: exponent), modulo: n)
        if power != expected { note("\(base)^\(ReferenceNumber(bigEndian: exponent)) mod \(n) = \(power), not \(expected)") }
      }
    }
    // MSE's own, the way Diffie-Hellman uses it: 160-bit exponents with the top bit set, and any 96 bytes as the base.
    for _ in 0..<12 {
      let base = ReferenceNumber(bigEndian: Self.bytes(96, &random))
      var exponent = [UInt8](Self.bytes(20, &random))
      exponent[0] |= 0x80
      let power = ReferenceNumber(bigEndian: MSE.modulus.power(base.bigEndian(count: 96), Data(exponent)))
      let expected = base.power(ReferenceNumber(bigEndian: Data(exponent)), modulo: Self.prime)
      if power != expected { note("MSE: \(base)^\(Data(exponent).hexString) = \(power), not \(expected)") }
    }
    #expect(problems.isEmpty, "\(problems.joined(separator: "\n"))")
  }

  @Test func theReferenceDividesCorrectly() {
    var random = SplitMix(seed: 0xD1_5E)
    for _ in 0..<300 {
      let aLength = Int(random.next() % 64)
      let a = ReferenceNumber(bigEndian: Self.bytes(aLength, &random))
      let bLength = 1 + Int(random.next() % 32)
      let b = ReferenceNumber(bigEndian: Self.bytes(bLength, &random) + Data([1]))
      let (quotient, remainder) = a.quotientAndRemainder(dividingBy: b)
      #expect(remainder < b)
      #expect(quotient * b + remainder == a)
    }
    // 1,000,000,007 · 998,244,353 = 998,244,353,000,000,000 + 7 · 998,244,353.
    let product = ReferenceNumber(998_244_359_987_710_471)
    #expect(ReferenceNumber(1_000_000_007) * ReferenceNumber(998_244_353) == product)
    #expect(product.quotientAndRemainder(dividingBy: ReferenceNumber(998_244_353)).quotient == ReferenceNumber(1_000_000_007))
    #expect((product + ReferenceNumber(5)) % ReferenceNumber(1_000_000_007) == ReferenceNumber(5))
  }

  // MARK: Helpers

  static func bytes(_ count: Int, _ random: inout SplitMix) -> Data {
    Data((0..<count).map { _ in UInt8.random(in: .min ... .max, using: &random) })
  }

  static func find(_ proof: Data) -> Data? { MSE.torrent(provenBy: proof, among: table) }

  /// How a handshake failed, or nil if it didn't.
  static func failure<T>(of engine: Task<T, any Error>) async -> MSE.Failure? {
    guard case .failure(let error) = await engine.result else { return nil }
    if let failure = error as? MSE.Failure { return failure }
    Issue.record("The handshake failed otherwise: \(error)")
    return nil
  }

  /// The engine answers a stranger who sends a whole handshake the way it's told.
  static func answer(
    skey: Data = EncryptionTests.skey, padA: Int = 0, padC: Int = 0, provide: UInt32 = 0x02, constant: Data = MSE.verificationConstant,
    payload: Data = Data("handshake".utf8), trailing: Data = Data(), allowPlaintext: Bool = false
  ) async throws -> (PeerTransport, Data) {
    let line = StrangerLine()
    let engine = Task { try await MSE.respond(channel: line, firstBytes: Data(), allowPlaintext: allowPlaintext) { Self.find($0) } }
    line.feed(Script.publicKey + Data(repeating: 0, count: padA))
    guard let yb = await line.read(exactly: 96) else { return try await engine.value }
    let secret = MSE.modulus.power(yb, Script.privateKey)
    var (request, keyA) = Script.request(secret: secret, skey: skey, provide: provide, padC: padC, payload: payload, constant: constant)
    if !trailing.isEmpty { request += keyA.process(trailing) }
    line.feed(request)
    return try await engine.value
  }

  /// The engine starts, and the answer comes the way it's told, at once with the key.
  static func start(padB: Int = 0, padD: Int = 0, select: UInt32 = 0x02, trailing: Data = Data(), allowPlaintext: Bool = false) async throws
    -> PeerTransport
  {
    let line = StrangerLine()
    let engine = Task {
      try await MSE.initiate(channel: line, skey: Self.skey, initialPayload: Data("handshake".utf8), allowPlaintext: allowPlaintext)
    }
    guard let ya = await line.read(exactly: 96) else { return try await engine.value }
    let secret = MSE.modulus.power(ya, Script.privateKey)
    var keyB = Script.cipher("keyB", secret, Self.skey)
    var reply = MSE.verificationConstant
    reply.appendBE(select)
    reply.appendBE(UInt16(padD))
    reply.append(Data(repeating: 0x77, count: padD))
    var answer = Script.publicKey + Data(repeating: 0, count: padB) + keyB.process(reply)
    if !trailing.isEmpty { answer += select == 0x02 ? keyB.process(trailing) : trailing }
    line.feed(answer)
    return try await engine.value
  }
}

extension ReferenceNumber {
  /// Moved up by any number of bits.
  func shifted(by bits: Int) -> ReferenceNumber {
    var result = self
    for _ in 0..<(bits / 16) { result = result * ReferenceNumber(1 << 16) }
    return result * ReferenceNumber(1 << UInt64(bits % 16))
  }
}

/// The stranger's part of a handshake, with the arithmetic of the specification.
private enum Script {
  static let privateKey = Data(repeating: 0xC3, count: 20)
  static let publicKey = MSE.modulus.power(Data([2]), privateKey)

  static func sha1(_ parts: Data...) -> Data { Hashing.sha1(parts.reduce(Data(), +)) }
  static func xor(_ a: Data, _ b: Data) -> Data { Data(zip(a, b).map { $0 ^ $1 }) }
  static func cipher(_ label: String, _ secret: Data, _ skey: Data) -> RC4 {
    var rc4 = RC4(key: sha1(Data(label.utf8), secret, skey))
    rc4.discard(1024)
    return rc4
  }

  /// Step 3: the hashes, then the constant, the methods, PadC and the payload, enciphered. The cipher goes on from there.
  static func request(secret: Data, skey: Data, provide: UInt32, padC: Int, payload: Data, constant: Data) -> (Data, RC4) {
    var keyA = cipher("keyA", secret, skey)
    var plain = constant
    plain.appendBE(provide)
    plain.appendBE(UInt16(padC))
    plain.append(Data(repeating: 0x5C, count: padC))
    plain.appendBE(UInt16(truncatingIfNeeded: payload.count))
    plain.append(payload)
    let bytes = sha1(Data("req1".utf8), secret) + xor(sha1(Data("req2".utf8), skey), sha1(Data("req3".utf8), secret)) + keyA.process(plain)
    return (bytes, keyA)
  }

  /// Starts a handshake against the engine and stops where it's told.
  static func start(on line: StrangerLine, skey: Data, stoppingAt stop: EncryptionTests.Stop) async {
    switch stop {
    case .silent: return
    case .partOfKey: return line.feed(Data(publicKey.prefix(50)))
    case .afterKey: return line.feed(publicKey)
    case .afterPadding: return line.feed(publicKey + Data(repeating: 0, count: 512))
    case .afterHash, .afterProof, .afterConstant: break
    }
    line.feed(publicKey + Data(repeating: 0, count: 100))
    guard let yb = await line.read(exactly: 96) else { return }
    let secret = MSE.modulus.power(yb, privateKey)
    let (request, _) = Self.request(secret: secret, skey: skey, provide: 0x02, padC: 0, payload: Data(), constant: MSE.verificationConstant)
    let count = [EncryptionTests.Stop.afterHash: 20, .afterProof: 40, .afterConstant: 48][stop] ?? 0
    line.feed(Data(request.prefix(count)))
  }
}

/// Time that moves only when a test moves it.
private final class BudgetClock: Sendable {
  private let instant = Mutex(ContinuousClock.now)
  var now: ContinuousClock.Instant { instant.withLock { $0 } }
  func advance(_ duration: Duration) { instant.withLock { $0 = $0.advanced(by: duration) } }
}

/// The other end of a connection in memory, played by a test, which counts what the engine takes from it and sends to it.
final class StrangerLine: PeerChannel {
  private struct State {
    var toEngine = Data()
    var fromEngine = Data()
    var engineWaits: (count: Int, isExact: Bool, continuation: CheckedContinuation<Data, any Error>)?
    var strangerWaits: (count: Int, continuation: CheckedContinuation<Data?, Never>)?
    var isClosed = false
    var takenByEngine = 0
    var sentByEngine = 0
  }
  private let state = Mutex(State())
  private let host: String

  init(host: String = "203.0.113.9") { self.host = host }

  var kind: PeerChannelKind { .tcp }
  var remoteAddress: PeerAddress? { PeerAddress(host: host, port: 6881) }
  var localAddress: PeerAddress? { nil }
  var isClosed: Bool { state.withLock { $0.isClosed } }
  var takenByEngine: Int { state.withLock { $0.takenByEngine } }
  var sentByEngine: Int { state.withLock { $0.sentByEngine } }

  func open(timeout: Duration) async throws {}
  func receive(exactly count: Int) async throws -> Data { try await engineTakes(count, isExact: true) }
  func receive(upTo maximum: Int) async throws -> Data { try await engineTakes(maximum, isExact: false) }

  func enqueue(_ data: Data, completion: @escaping @Sendable ((any Error)?) -> Void) {
    let (isOpen, woken) = state.withLock { s -> (Bool, (CheckedContinuation<Data?, Never>, Data)?) in
      guard !s.isClosed else { return (false, nil) }
      s.fromEngine.append(data)
      s.sentByEngine += data.count
      guard let waiter = s.strangerWaits, s.fromEngine.count >= waiter.count else { return (true, nil) }
      s.strangerWaits = nil
      let taken = Data(s.fromEngine.prefix(waiter.count))
      s.fromEngine = Data(s.fromEngine.dropFirst(waiter.count))
      return (true, (waiter.continuation, taken))
    }
    if let woken { woken.0.resume(returning: woken.1) }
    completion(isOpen ? nil : ChannelError.closed)
  }

  func close() {
    let (engine, stranger) = state.withLock { s -> (CheckedContinuation<Data, any Error>?, CheckedContinuation<Data?, Never>?) in
      s.isClosed = true
      defer {
        s.engineWaits = nil
        s.strangerWaits = nil
      }
      return (s.engineWaits?.continuation, s.strangerWaits?.continuation)
    }
    engine?.resume(throwing: ChannelError.closed)
    stranger?.resume(returning: nil)
  }

  /// The stranger sends.
  func feed(_ data: Data) {
    let woken = state.withLock { s -> (CheckedContinuation<Data, any Error>, Data)? in
      guard !s.isClosed else { return nil }
      s.toEngine.append(data)
      guard let waiter = s.engineWaits, let taken = Self.serve(&s, waiter.count, isExact: waiter.isExact) else { return nil }
      s.engineWaits = nil
      return (waiter.continuation, taken)
    }
    if let woken { woken.0.resume(returning: woken.1) }
  }

  /// The stranger reads what the engine sent, or nil once the connection is closed without it.
  func read(exactly count: Int) async -> Data? {
    await withCheckedContinuation { continuation in
      let ready: Data?? = state.withLock { s in
        if s.fromEngine.count >= count {
          let taken = Data(s.fromEngine.prefix(count))
          s.fromEngine = Data(s.fromEngine.dropFirst(count))
          return .some(taken)
        }
        if s.isClosed { return .some(nil) }
        s.strangerWaits = (count, continuation)
        return nil
      }
      if let ready { continuation.resume(returning: ready) }
    }
  }

  private func engineTakes(_ count: Int, isExact: Bool) async throws -> Data {
    guard count > 0 else { return Data() }
    return try await withCheckedThrowingContinuation { continuation in
      let ready: Result<Data, any Error>? = state.withLock { s in
        if let data = Self.serve(&s, count, isExact: isExact) { return .success(data) }
        if s.isClosed { return .failure(ChannelError.closed) }
        s.engineWaits = (count, isExact, continuation)
        return nil
      }
      if let ready { continuation.resume(with: ready) }
    }
  }

  private static func serve(_ s: inout State, _ count: Int, isExact: Bool) -> Data? {
    guard isExact ? s.toEngine.count >= count : !s.toEngine.isEmpty else { return nil }
    let taken = Data(s.toEngine.prefix(count))
    s.toEngine = Data(s.toEngine.dropFirst(taken.count))
    s.takenByEngine += taken.count
    return taken
  }
}
