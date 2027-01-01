import Foundation
import Testing
@testable import TorrentCore

/// Every input that ever broke one of TorrentCore's entrances stays a test: the files in Fuzz/Regressions/<entrance> run with
/// every test run, through the same code as the attack tests (Fuzz/CoreEntrances.swift). The entrances' seeds run too, so a
/// change that breaks an entrance shows here and not only at night.
///
/// To add one, put the file that libFuzzer or swirl-fuzz saved (crash-…, timeout-…, oom-…) into that folder, under a name that
/// says what it does, once the problem is fixed.
@Suite("Fuzz regressions: TorrentCore", .timeLimit(.minutes(5)))
struct CoreFuzzRegressionTests {
  static let folder = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    .appending(path: "Fuzz/Regressions")

  /// The files in an entrance's folder, by name.
  static func regressions(_ name: String) -> [(name: String, data: Data)] {
    let folder = folder.appending(path: name)
    let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
    return names.filter { !$0.hasPrefix(".") }.sorted().compactMap { file in
      (try? Data(contentsOf: folder.appending(path: file))).map { (file, $0) }
    }
  }

  @Test(arguments: CoreFuzz.parsers.map { $0.name }) func replays(_ name: String) throws {
    let entrance = try #require(CoreFuzz.parsers.first { $0.name == name })
    let inputs = entrance.seeds().enumerated().map { ("seed \($0.offset)", $0.element) } + Self.regressions(name).map { ($0.name, $0.data) }
    #expect(!inputs.isEmpty)
    for (file, data) in inputs {
      do { try entrance.run(Data(data.prefix(entrance.maxLength))) } catch { Issue.record("\(name), \(file): \(error)") }
    }
  }
}
