import Foundation
import Testing
@testable import RemoteKit

/// Every input that ever broke one of RemoteKit's entrances stays a test, as for TorrentCore (see its FuzzRegressionTests):
/// the files in Fuzz/Regressions/<entrance> and the entrances' seeds run through the same code as the attack tests
/// (Fuzz/RemoteEntrances.swift).
@Suite("Fuzz regressions: RemoteKit", .timeLimit(.minutes(5)))
struct RemoteFuzzRegressionTests {
  @Test(arguments: RemoteFuzz.parsers.map(\.name)) func replays(_ name: String) throws {
    let entrance = try #require(RemoteFuzz.parsers.first { $0.name == name })
    let inputs = FuzzReplay.inputs(name, seeds: entrance.seeds(), maxLength: entrance.maxLength)
    #expect(!inputs.isEmpty)
    for (file, data) in inputs {
      do { try entrance.run(data) } catch { Issue.record("\(name), \(file): \(error)") }
    }
  }
}
