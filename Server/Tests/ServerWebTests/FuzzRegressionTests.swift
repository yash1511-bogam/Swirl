import Foundation
import Testing

@testable import ServerWeb

/// Every input that ever broke one of the web page's entrances stays a test: the files in Server/ServerFuzz/Regressions/<entrance>
/// and the entrances' seeds run through the same code as the attack tests (Fuzz/WebEntrances.swift), so a change that breaks an
/// entrance shows here and not only at night.
@Suite("Fuzz regressions: ServerWeb", .timeLimit(.minutes(5)))
struct WebFuzzRegressionTests {
  @Test(arguments: ServerWebFuzz.parsers.map(\.name)) func replays(_ name: String) throws {
    let entrance = try #require(ServerWebFuzz.parsers.first { $0.name == name })
    let inputs = FuzzReplay.inputs(name, seeds: entrance.seeds(), maxLength: entrance.maxLength)
    #expect(!inputs.isEmpty)
    for (file, data) in inputs {
      do { try entrance.run(data) } catch { Issue.record("\(name), \(file): \(error)") }
    }
  }

  /// The seeds of a sign-in are signed by this process's key, so the first of them has to be taken.
  @Test func signsInWithTheSeedThatsRight() throws {
    let seed = try #require(ServerWebFuzz.ceremonySeeds.dropFirst().first)
    var bytes = FuzzBytes(seed)
    _ = bytes.byte()
    let client = bytes.chunk(), signed = bytes.chunk(), signature = bytes.chunk()
    let passkey = try #require(ServerWebFuzz.Signer.passkey)
    let count = try WebAuthn.signIn(
      clientDataJSON: client, authenticatorData: signed, signature: signature, userHandle: ServerWebFuzz.user, expectedUser: ServerWebFuzz.user,
      challenge: ServerWebFuzz.signInChallenge, party: ServerWebFuzz.party, passkey: passkey)
    #expect(count == 9)
  }
}
