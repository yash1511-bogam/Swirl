import Foundation
import Testing
@testable import NetworkRoute

/// Every input that ever broke one of NetworkRoute's entrances stays a test, as for TorrentCore (see its FuzzRegressionTests):
/// the files in Fuzz/Regressions/<entrance> and the entrances' seeds run through the same code as the attack tests
/// (Fuzz/RouteEntrances.swift).
@Suite("Fuzz regressions: NetworkRoute", .serialized, .timeLimit(.minutes(5)))
struct RouteFuzzRegressionTests {
  @Test(arguments: RouteFuzz.parsers.map(\.name)) func replays(_ name: String) throws {
    let entrance = try #require(RouteFuzz.parsers.first { $0.name == name })
    let inputs = FuzzReplay.inputs(name, seeds: entrance.seeds(), maxLength: entrance.maxLength)
    #expect(!inputs.isEmpty)
    for (file, data) in inputs {
      do { try entrance.run(data) } catch { Issue.record("\(name), \(file): \(error)") }
    }
  }

  /// One at a time: they share servers and sessions on this Mac.
  @Test(arguments: RouteFuzz.exchanges.map(\.name)) func plays(_ name: String) async throws {
    let entrance = try #require(RouteFuzz.exchanges.first { $0.name == name })
    let inputs = FuzzReplay.inputs(name, seeds: entrance.seeds(), maxLength: entrance.maxLength)
    #expect(!inputs.isEmpty)
    for (file, data) in inputs {
      do { try await entrance.run(data) } catch { Issue.record("\(name), \(file): \(error)") }
    }
  }
}
