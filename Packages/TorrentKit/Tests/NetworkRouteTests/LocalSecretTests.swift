import Foundation
import Testing

@testable import NetworkRoute

/// The random parts in the addresses of the servers on this device, which other apps can reach but mustn't guess.
@Suite struct LocalSecretTests {
  @Test func eachFileHasItsOwnToken() {
    let secret = LocalSecret()
    let first = secret.token(for: "abc/0"), second = secret.token(for: "abc/1")
    #expect(first.count == 32 && first.allSatisfy(\.isHexDigit))
    #expect(first != second)
    #expect(secret.token(for: "abc/0") == first)
    // Another start has other tokens for the same files.
    #expect(LocalSecret().token(for: "abc/0") != first)
  }

  @Test func onlyTheRightTokenOpens() {
    let secret = LocalSecret(), token = secret.token(for: "abc/0")
    #expect(secret.opens(token, "abc/0"))
    #expect(!secret.opens(token, "abc/1"))
    #expect(!secret.opens(token.dropLast(), "abc/0"))
    #expect(!secret.opens(token + "0", "abc/0"))
    #expect(!secret.opens(String(token.reversed()), "abc/0"))
    #expect(!secret.opens("", "abc/0"))
    var changed = Array(token)
    changed[31] = changed[31] == "0" ? "1" : "0"
    #expect(!secret.opens(String(changed), "abc/0"))
  }

  @Test func comparesLikeEquality() {
    #expect(LocalSecret.same("", ""))
    #expect(LocalSecret.same("abc", "abc"))
    #expect(!LocalSecret.same("abc", "abd"))
    #expect(!LocalSecret.same("abc", "ab"))
    #expect(!LocalSecret.same("ab", "abc"))
    #expect(!LocalSecret.same("abc", "ABC"))
    #expect(LocalSecret.same("abc"[...], "abc"))
  }

  @Test func randomPartsHave128Bits() {
    let parts = (0..<100).map { _ in LocalSecret.random() }
    #expect(parts.allSatisfy { $0.count == 32 && $0.allSatisfy(\.isHexDigit) })
    #expect(Set(parts).count == parts.count)
  }

  @Test func guessingSlowsDownOnceTheSpareOnesAreUsed() {
    let limit = GuessLimit(spare: 4)
    #expect(!limit.isSlowed)
    for _ in 0..<3 { limit.wrong() }
    #expect(!limit.isSlowed)
    limit.wrong()
    limit.wrong()
    #expect(limit.isSlowed)
  }
}
