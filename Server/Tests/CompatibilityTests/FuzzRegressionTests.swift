import Foundation
import Testing

@testable import Compatibility

/// Every input that ever broke one of the interfaces' entrances stays a test, as for the web page's (see ServerWebTests'
/// FuzzRegressionTests): the files in Server/ServerFuzz/Regressions/<entrance> and the entrances' seeds run through the same
/// code as the attack tests (Fuzz/CompatibilityEntrances.swift).
@Suite("Fuzz regressions: Compatibility", .timeLimit(.minutes(5)))
struct CompatibilityFuzzRegressionTests {
  @Test(arguments: CompatibilityFuzz.parsers.map(\.name)) func replays(_ name: String) throws {
    let entrance = try #require(CompatibilityFuzz.parsers.first { $0.name == name })
    let inputs = FuzzReplay.inputs(name, seeds: entrance.seeds(), maxLength: entrance.maxLength)
    #expect(!inputs.isEmpty)
    for (file, data) in inputs {
      do { try entrance.run(data) } catch { Issue.record("\(name), \(file): \(error)") }
    }
  }

  @Test(arguments: CompatibilityFuzz.exchanges.map(\.name)) func plays(_ name: String) async throws {
    let entrance = try #require(CompatibilityFuzz.exchanges.first { $0.name == name })
    let inputs = FuzzReplay.inputs(name, seeds: entrance.seeds(), maxLength: entrance.maxLength)
    #expect(!inputs.isEmpty)
    for (file, data) in inputs {
      do { try await entrance.run(data) } catch { Issue.record("\(name), \(file): \(error)") }
    }
  }
}
