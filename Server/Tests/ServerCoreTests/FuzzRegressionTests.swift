import Foundation
import Testing

@testable import ServerCore

/// Every input that ever broke one of ServerCore's entrances stays a test, as for the web page's (see ServerWebTests'
/// FuzzRegressionTests): the files in Server/ServerFuzz/Regressions/<entrance> and the entrances' seeds run through the same
/// code as the attack tests (Fuzz/HeadEntrances.swift).
@Suite("Fuzz regressions: ServerCore", .timeLimit(.minutes(5)))
struct ServerCoreFuzzRegressionTests {
  @Test(arguments: ServerCoreFuzz.parsers.map(\.name)) func replays(_ name: String) throws {
    let entrance = try #require(ServerCoreFuzz.parsers.first { $0.name == name })
    let inputs = FuzzReplay.inputs(name, seeds: entrance.seeds(), maxLength: entrance.maxLength)
    #expect(!inputs.isEmpty)
    for (file, data) in inputs {
      do { try entrance.run(data) } catch { Issue.record("\(name), \(file): \(error)") }
    }
  }
}
