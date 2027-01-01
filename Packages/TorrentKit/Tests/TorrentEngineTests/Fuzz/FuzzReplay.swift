import Foundation

// Shared by the regression tests of every module but TorrentCore, through a link in each one's Fuzz folder.

/// What an entrance's regression test replays: its seeds, and the files in Fuzz/Regressions/<entrance>, which are what once
/// broke it. Each is cut to the entrance's longest input, as the fuzzer cuts them.
enum FuzzReplay {
  /// Packages/TorrentKit/Fuzz/Regressions, from this file's place in Tests/<module>/Fuzz.
  static let folder = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    .deletingLastPathComponent().appending(path: "Fuzz/Regressions")

  static func inputs(_ name: String, seeds: [Data], maxLength: Int) -> [(name: String, data: Data)] {
    let folder = folder.appending(path: name)
    let files = ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).filter { !$0.hasPrefix(".") }.sorted()
    let saved = files.compactMap { file in (try? Data(contentsOf: folder.appending(path: file))).map { (name: file, data: $0) } }
    let seeds = seeds.enumerated().map { (name: "seed \($0.offset)", data: $0.element) }
    return (seeds + saved).map { (name: $0.name, data: Data($0.data.prefix(maxLength))) }
  }
}
