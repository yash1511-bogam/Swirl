import Foundation
import Testing
@testable import RemoteKit

/// CPace with X25519 and SHA-512 against the test vectors of draft-irtf-cfrg-cpace-21, appendices A.1, A.3 and B.1.
@Suite("CPace")
struct CPaceTests {
  private func hex(_ text: String) -> Data { Data(hex: text.filter { !$0.isWhitespace })! }

  private let password = Data("Password".utf8)
  private var channel: Data { hex("0b415f696e69746961746f720b425f726573706f6e646572") }
  private var session: Data { hex("7e4b4791d6a8ef019b936c79fb7f2c57") }
  private var ya: Data { hex("21b4f4bd9e64ed355c3eb676a28ebedaf6d8f17bdc365995b319097153044080") }
  private var yb: Data { hex("848b0779ff415f0af4ea14df9dd1d3c29ac41d836c7808896c4eba19c51ac40a") }
  private var shareA: Data { hex("1d13c89278cdadd826f6d8d7f887701430f8380ddc17611cdd6dc989ce0c9f32") }
  private var shareB: Data { hex("248cccf6d5cdc3646f0ad593f9e6cef4e69d4945f8372e623512ecea32185623") }
  private var secret: Data { hex("5b067effbdc0b2a0e1d907b21ebb25cfedb96a852179a847c37e43ee71322c6b") }

  @Test func prependsLengths() {
    #expect(CPace.prependLength(Data()) == hex("00"))
    #expect(CPace.prependLength(Data("1234".utf8)) == hex("0431323334"))
    #expect(CPace.prependLength(Data(0..<127)) == Data([0x7F]) + Data(0..<127))
    #expect(CPace.prependLength(Data(0..<128)) == Data([0x80, 0x01]) + Data(0..<128))
    #expect(CPace.lengthValues(Data("1234".utf8), Data("5".utf8), Data(), Data("678".utf8)) == hex("043132333401350003363738"))
  }

  @Test func ordersConcatenation() {
    #expect(!CPace.isLarger(Data([0]), than: Data([0, 0])))
    #expect(CPace.isLarger(Data([1]), than: Data([0, 0])))
    #expect(CPace.isLarger(Data([0, 0]), than: Data([0])))
    #expect(!CPace.isLarger(Data([0, 0]), than: Data([1])))
    #expect(!CPace.isLarger(Data([0, 1]), than: Data([1])))
    #expect(!CPace.isLarger(Data("ABCD".utf8), than: Data("BCD".utf8)))
    #expect(CPace.orderedConcatenation(Data("ABCD".utf8), Data("BCD".utf8)) == hex("6f6342434441424344"))
    #expect(CPace.orderedConcatenation(Data("BCD".utf8), Data("ABCDE".utf8)) == hex("6f634243444142434445"))
  }

  @Test func makesTheGenerator() {
    let string = CPace.generatorString(password: password, channel: channel, session: session)
    #expect(
      string
        == hex(
          """
          0843506163653235350850617373776f72646d000000000000000000
          00000000000000000000000000000000000000000000000000000000
          00000000000000000000000000000000000000000000000000000000
          00000000000000000000000000000000000000000000000000000000
          00000000000000000000000000000000180b415f696e69746961746f
          720b425f726573706f6e646572107e4b4791d6a8ef019b936c79fb7f
          2c57
          """))
    let hash = CPace.generatorHash(string)
    #expect(hash == hex("03998087bdb1a2617bbe25ef5a7c18cd4f84f902328701790958755ee4aed1d3"))
    // The highest bit is ignored.
    let field = Field25519(bytes: [UInt8](hash))
    #expect(Data(field.bytes) == hex("03998087bdb1a2617bbe25ef5a7c18cd4f84f902328701790958755ee4aed153"))
    #expect(Data(Elligator2.map(field)) == hex("d04bf6d41f6a289632a2e929fa29bebd51092512a7829fdde7d314b62f05a73f"))
    #expect(CPace.generator(password: password, channel: channel, session: session) == hex("d04bf6d41f6a289632a2e929fa29bebd51092512a7829fdde7d314b62f05a73f"))
  }

  @Test func makesSharesAndTheSecret() throws {
    let generator = CPace.generator(password: password, channel: channel, session: session)
    #expect(CPace.multiply(ya, generator) == shareA)
    #expect(CPace.multiply(yb, generator) == shareB)
    #expect(CPace.multiply(ya, shareB) == secret)
    #expect(CPace.multiply(yb, shareA) == secret)
  }

  @Test func makesTheSessionKey() {
    let ada = Data("ADa".utf8), adb = Data("ADb".utf8)
    let initiatorResponder = CPace.transcriptInitiatorResponder(shareA, ada, shareB, adb)
    #expect(
      initiatorResponder
        == hex(
          "201d13c89278cdadd826f6d8d7f887701430f8380ddc17611cdd6dc989ce0c9f320341446120248cccf6d5cdc3646f0ad593f9e6cef4e69d4945f8372e623512ecea3218562303414462"
        ))
    #expect(
      CPace.sessionKey(session: session, secret: secret, transcript: initiatorResponder)
        == hex(
          "6e19b875f7a561d6b3ca3dbb9ef42ac55de3e717881018204b8922b4d5e53bb2aa82c300bea7b65d2b671da71922ddf6472301b79bc270adfa8bf413285f2263"))
    let ordered = CPace.transcriptOrdered(shareA, ada, shareB, adb)
    #expect(
      ordered
        == hex(
          "6f6320248cccf6d5cdc3646f0ad593f9e6cef4e69d4945f8372e623512ecea3218562303414462201d13c89278cdadd826f6d8d7f887701430f8380ddc17611cdd6dc989ce0c9f3203414461"
        ))
    #expect(
      CPace.sessionKey(session: session, secret: secret, transcript: ordered)
        == hex(
          "eef745e2f6e7ae2b1a1e53da340e777167a07fe150436648c51fb199c11f3cbabfc683a2b48e1af5881940dc398d375c95e6b4ae9948a45b8770de0656382be4"))
  }

  /// B.1.10: points of low order give the neutral element, which ends the run, and the highest bit is cleared before anything else.
  @Test func refusesPointsOfLowOrder() {
    let scalar = hex("af46e36bf0527c9d3b16154b82465edd62144c0ac1fc5a18506a2244ba449aff")
    let vectors: [(String, String?)] = [
      ("0000000000000000000000000000000000000000000000000000000000000000", nil),
      ("0100000000000000000000000000000000000000000000000000000000000000", nil),
      ("ecffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff7f", nil),
      ("e0eb7a7c3b41b8ae1656e3faf19fc46ada098deb9c32b1fd866205165f49b800", nil),
      ("5f9c95bca3508c24b1d0b1559c83ef5b04445cc4581c8e86d8224eddd09f1157", nil),
      ("edffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff7f", nil),
      ("daffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff", "d8e2c776bbacd510d09fd9278b7edcd25fc5ae9adfba3b6e040e8d3b71b21806"),
      ("eeffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff7f", nil),
      ("dbffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff", "c85c655ebe8be44ba9c0ffde69f2fe10194458d137f09bbff725ce58803cdb38"),
      ("d9ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff", "db64dafa9b8fdd136914e61461935fe92aa372cb056314e1231bc4ec12417456"),
      ("cdeb7a7c3b41b8ae1656e3faf19fc46ada098deb9c32b1fd866205165f49b880", "e062dcd5376d58297be2618c7498f55baa07d7e03184e8aada20bca28888bf7a"),
      ("4c9c95bca3508c24b1d0b1559c83ef5b04445cc4581c8e86d8224eddd09f11d7", "993c6ad11c4c29da9a56f7691fd0ff8d732e49de6250b6c2e80003ff4629a175"),
    ]
    for (point, expected) in vectors {
      #expect(CPace.multiply(scalar, hex(point)) == expected.map(hex), "\(point)")
    }
    #expect(CPace.multiply(Data(count: 31), Data(count: 32)) == nil)
  }

  @Test func doesFieldArithmetic() {
    let three = Field25519(small: 3), seven = Field25519(small: 7)
    #expect((three * seven).bytes == Field25519(small: 21).bytes)
    #expect((three * three.inverse).bytes == Field25519.one.bytes)
    #expect((Field25519.zero - Field25519.one + Field25519.one).bytes == Field25519.zero.bytes)
    #expect(Field25519(small: 4).isSquare)
    // 2 has no square root modulo 2^255 - 19, which is why Elligator 2 uses it.
    #expect(!Field25519(small: 2).isSquare)
    // p itself is zero, and p + 1 is one.
    #expect(Field25519(bytes: [0xED] + [UInt8](repeating: 0xFF, count: 30) + [0x7F]).bytes == Field25519.zero.bytes)
    #expect(Field25519(bytes: [0xEE] + [UInt8](repeating: 0xFF, count: 30) + [0x7F]).bytes == Field25519.one.bytes)
  }

  @Test func pairsByCode() throws {
    let client = Data.random(32), server = Data.random(32), binding = Data.random(32)
    let initiator = try #require(CodePairing.Initiator(code: "12345678", client: client, server: server, session: binding))
    let responder = try #require(
      CodePairing.Responder(code: "12345678", client: client, server: server, session: binding, clientShare: initiator.share))
    let confirmation = try #require(initiator.finish(serverShare: responder.share, serverConfirmation: responder.confirmation))
    #expect(confirmation == responder.expected)

    let wrong = try #require(CodePairing.Responder(code: "12345679", client: client, server: server, session: binding, clientShare: initiator.share))
    #expect(initiator.finish(serverShare: wrong.share, serverConfirmation: wrong.confirmation) == nil)
    // Someone in between has keys of their own, and another connection.
    let between = try #require(CodePairing.Responder(code: "12345678", client: client, server: .random(32), session: binding, clientShare: initiator.share))
    #expect(initiator.finish(serverShare: between.share, serverConfirmation: between.confirmation) == nil)
    let elsewhere = try #require(CodePairing.Responder(code: "12345678", client: client, server: server, session: .random(32), clientShare: initiator.share))
    #expect(initiator.finish(serverShare: elsewhere.share, serverConfirmation: elsewhere.confirmation) == nil)
  }
}
