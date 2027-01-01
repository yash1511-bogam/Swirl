import Foundation
import Testing
@testable import TorrentEngine

/// Every input that ever broke one of TorrentEngine's entrances stays a test, as for TorrentCore (see its FuzzRegressionTests):
/// the files in Fuzz/Regressions/<entrance> and the entrances' seeds run through the same code as the attack tests
/// (Fuzz/EngineEntrances.swift and the files beside it).
@Suite("Fuzz regressions: TorrentEngine", .serialized, .timeLimit(.minutes(15)))
struct EngineFuzzRegressionTests {
  @Test(arguments: EngineFuzz.parsers.map(\.name)) func replays(_ name: String) throws {
    let entrance = try #require(EngineFuzz.parsers.first { $0.name == name })
    let inputs = FuzzReplay.inputs(name, seeds: entrance.seeds(), maxLength: entrance.maxLength)
    #expect(!inputs.isEmpty)
    for (file, data) in inputs {
      do { try entrance.run(data) } catch { Issue.record("\(name), \(file): \(error)") }
    }
  }

  /// One at a time: they share servers and sessions on this Mac.
  @Test(arguments: EngineFuzz.exchanges.map(\.name)) func plays(_ name: String) async throws {
    let entrance = try #require(EngineFuzz.exchanges.first { $0.name == name })
    let inputs = FuzzReplay.inputs(name, seeds: entrance.seeds(), maxLength: entrance.maxLength)
    #expect(!inputs.isEmpty)
    for (file, data) in inputs {
      do { try await entrance.run(data) } catch { Issue.record("\(name), \(file): \(error)") }
    }
    await EngineFuzz.finish()
  }
}
