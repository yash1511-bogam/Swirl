import Foundation

extension RunResult {
  /// Runs of the same set and place that ran side by side, each with some of the clients (the nightly jobs on Linux), as one
  /// run for the tables: every cell once, in the matrix's order, with what each run found out about its clients.
  public static func merged(_ runs: [RunResult]) throws -> RunResult {
    guard let first = runs.first else { throw InteropError.io("No results to put together") }
    guard runs.allSatisfy({ $0.set == first.set && $0.placement == first.placement }) else {
      throw InteropError.io("These results are of different sets or places, so they aren't parts of one run")
    }
    guard runs.count > 1 else { return first }
    var cells: [CellResult] = []
    var seen = Set<String>()
    for run in runs {
      for cell in run.cells where seen.insert(cell.id).inserted { cells.append(cell) }
    }
    let order = Dictionary(uniqueKeysWithValues: Matrix.cells(first.set).enumerated().map { ($0.element.id, $0.offset) })
    cells = cells.enumerated().sorted { (order[$0.element.id] ?? Int.max, $0.offset) < (order[$1.element.id] ?? Int.max, $1.offset) }.map { $0.element }
    var versions: [String: String] = [:]
    var images: [String: String] = [:]
    var warnings: [String] = []
    var commits: [String] = []
    for run in runs {
      versions.merge(run.versions) { _, new in new }
      images.merge(run.images) { _, new in new }
      for warning in run.warnings where !warnings.contains(warning) { warnings.append(warning) }
      if !commits.contains(run.swirl) { commits.append(run.swirl) }
    }
    // Parts of one run test one commit; anything else is said, not hidden.
    if commits.count > 1 { warnings.append("The parts tested different commits of Swirl: \(commits.joined(separator: ", ")).") }
    return RunResult(
      started: runs.map(\.started).min() ?? first.started, finished: runs.map(\.finished).max() ?? first.finished, set: first.set,
      placement: first.placement, swirl: commits.joined(separator: ", "), sandboxed: runs.contains(where: \.sandboxed), versions: versions,
      images: images, warnings: warnings, cells: cells)
  }
}
