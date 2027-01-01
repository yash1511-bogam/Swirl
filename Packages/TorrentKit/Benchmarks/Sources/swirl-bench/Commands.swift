import BenchKit
import BenchScenarios
import BenchSwarm
import Foundation

/// The command line. `run` measures and is all most people need; the rest are its parts, for the processes it starts and
/// for the phones.
enum Commands {
  static let usage = """
    Usage: swirl-bench <command> [options]

      run         Measures every scenario and the small measurements, and writes the results.
                  --size full|quick  --repeat N  --scenario NAME,…  --no-micro
                  --others qbittorrent,transmission  --line 1gbit,unlimited  --check-data sparse|random
                  --output FILE  --markdown FILE  --baseline FILE [--slower 5 --memory 10 --confirm --allow-other-machine]
                  --commit SHA  --label NAME  --include FILE  --logs FOLDER  --keep
                  --qbittorrent PATH  --transmission PATH  --aria2 PATH  --sample-interval SECONDS
                  Exits with 3 if a run didn't finish, and with 4 if every run finished but a target of the roadmap was
                  missed (with --baseline, with 1 if something got worse).
      compare     RESULTS BASELINE [--slower 5 --memory 10 --markdown FILE --allow-other-machine]
                  Exits with 1 if something got slower or needs more memory than allowed.
      report      RESULTS [--markdown FILE]
      micro       [--output FILE --filter TEXT --samples N --commit SHA]
      library     --count N --output FOLDER --download-dir PATH
                  A library of paused transfers for the phones' measurements.
      android     [--adb PATH --serial ID --library FILE --launches N --swipes N --idle SECONDS --package NAME --output FILE
                  --commit SHA --blocklist]
      scenarios   Lists the scenarios.

    The workspace is $SWIRL_BENCH_WORK, or ~/Library/Caches/SwirlBenchmarks. See Docs/PERFORMANCE.md.
    """

  static func main(_ arguments: [String]) async throws -> Int32 {
    let command = arguments.first ?? "help"
    let rest = Array(arguments.dropFirst())
    switch command {
    case "run": return try await run(rest)
    case "compare": return try compare(rest)
    case "report": return try report(rest)
    case "micro": return try await micro(rest)
    case "subject": return try await subject(rest)
    case "swarm": return try swarm(rest)
    case "library": return try await library(rest)
    case "android": return try await android(rest)
    case "scenarios":
      for name in ScenarioName.allCases { print("\(name.rawValue.padding(toLength: 22, withPad: " ", startingAt: 0))\(name.title)") }
      return 0
    case "help", "--help", "-h":
      print(usage)
      return 0
    default:
      error("There's no command “\(command)”.\n\n\(usage)")
      return 2
    }
  }

  static func error(_ text: String) { FileHandle.standardError.write(Data((text + "\n").utf8)) }

  /// Progress goes to standard error, so that standard output stays for what's asked for.
  static func say(_ text: String) { error(text) }

  // MARK: run

  static func run(_ arguments: [String]) async throws -> Int32 {
    let options = try Arguments(
      arguments, flags: ["no-micro", "confirm", "allow-other-machine", "keep"],
      options: [
        "size", "repeat", "scenario", "others", "line", "check-data", "output", "markdown", "baseline", "slower", "memory", "commit", "label",
        "include", "logs", "qbittorrent", "transmission", "aria2", "sample-interval",
      ])
    guard let size = Size(rawValue: options.value("size") ?? "full") else { throw Arguments.Problem.invalid("size", options.value("size") ?? "") }
    let names = options.list("scenario") + options.positional
    var scenarios: [ScenarioName] = []
    for name in names where name != "micro" {
      guard let scenario = ScenarioName(rawValue: name) else { throw Arguments.Problem.invalid("scenario", name) }
      scenarios.append(scenario)
    }
    var conductor = ConductorOptions(executable: executable(), workspace: Workspace.standard(), commit: options.value("commit") ?? "unknown")
    conductor.size = size
    conductor.repetitions = try options.int("repeat", default: size == .full ? 3 : 1, in: 1...50)
    if !scenarios.isEmpty || !names.isEmpty { conductor.scenarios = scenarios }
    conductor.micro = !options.flag("no-micro") && (names.isEmpty || names.contains("micro"))
    conductor.others = options.list("others")
    for other in conductor.others where !["qbittorrent", "transmission"].contains(other) { throw Arguments.Problem.invalid("others", other) }
    let lines = options.list("line")
    if !lines.isEmpty {
      conductor.lines = try lines.map { name in
        if name == "unlimited" { return nil }
        guard let line = LineProfile.named(name) else { throw Arguments.Problem.invalid("line", name) }
        return line
      }
    }
    switch options.value("check-data") ?? "sparse" {
    case "sparse": conductor.checkData = .zeros
    case "random": conductor.checkData = .random
    case let other: throw Arguments.Problem.invalid("check-data", other)
    }
    conductor.label = options.value("label")
    conductor.qbittorrent = options.value("qbittorrent").map { URL(filePath: $0) }
    conductor.transmission = options.value("transmission").map { URL(filePath: $0) }
    conductor.aria2 = options.value("aria2").map { URL(filePath: $0) }
    conductor.sampleInterval = try options.double("sample-interval", default: 0.2, in: 0.02...10)
    conductor.includes = options.list("include").map { URL(filePath: $0) }
    conductor.logs = options.value("logs").map { URL(filePath: $0) }
    conductor.keepRuns = options.flag("keep")

    let output = URL(filePath: options.value("output") ?? "results.json")
    let markdown = options.value("markdown").map { URL(filePath: $0) }
    var results = await Conductor(options: conductor, say: { say($0) }).run()
    try write(results, to: output, markdown: markdown)
    say("Results: \(output.path)")

    guard let baselinePath = options.value("baseline") else {
      let failed = results.failures.filter { $0.client == "swirl" }
      if !failed.isEmpty { return 3 }
      return results.missedTargets.isEmpty ? 0 : 4
    }
    let baselineURL = URL(filePath: baselinePath)
    guard FileManager.default.fileExists(atPath: baselineURL.path) else {
      say("There's no baseline at \(baselineURL.path) yet. Keep these results as one: run.sh --record.")
      if results.failures.contains(where: { $0.client == "swirl" }) { return 3 }
      return results.missedTargets.isEmpty ? 0 : 4
    }
    let baseline = try BenchResults.load(from: baselineURL)
    let thresholds = Comparison.Thresholds(
      slower: try options.double("slower", default: 5, in: 0...100) / 100, memory: try options.double("memory", default: 10, in: 0...100) / 100)
    var comparison = try Comparison(current: results, baseline: baseline, thresholds: thresholds, allowOtherMachine: options.flag("allow-other-machine"))
    if comparison.raisesAlarm, options.flag("confirm") {
      // One slow run can be the machine; twice in a row it's the code.
      let suspects = Set(comparison.regressions.map { $0.key.scenario.hasPrefix("micro.") ? "micro" : $0.key.scenario })
      say("Measuring again to be sure: \(suspects.sorted().joined(separator: ", "))")
      var again = conductor
      again.scenarios = conductor.scenarios.filter { suspects.contains($0.rawValue) }
      again.micro = conductor.micro && suspects.contains("micro")
      // The internals' numbers come from their own program, which isn't run again: they're carried over as they were.
      again.includes = conductor.includes
      if !again.scenarios.isEmpty || again.micro {
        let second = await Conductor(options: again, say: { say($0) }).run()
        let retried = Set(second.runs.map { $0.scenario.hasPrefix("micro.") ? "micro" : $0.scenario })
        results.runs = results.runs.filter { !retried.contains($0.scenario.hasPrefix("micro.") ? "micro" : $0.scenario) } + second.runs
        try write(results, to: output, markdown: markdown)
        let confirmation = try Comparison(current: results, baseline: baseline, thresholds: thresholds, allowOtherMachine: options.flag("allow-other-machine"))
        comparison = comparison.confirmed(by: confirmation)
      }
    }
    let text = Report.markdown(comparison, thresholds: thresholds)
    print(text)
    if let markdown { try Data(("\n## Against the baseline\n\n" + text).utf8).append(to: markdown) }
    if comparison.raisesAlarm { return 1 }
    // A target that was missed fails the run, also when nothing got worse than the baseline.
    for missed in results.missedTargets {
      say("Missed: \(missed.scenario) \(missed.target.metric) should be \(missed.target.text) (\(missed.target.source))")
    }
    return results.missedTargets.isEmpty ? 0 : 4
  }

  static func write(_ results: BenchResults, to output: URL, markdown: URL?) throws {
    try results.write(to: output)
    if let markdown {
      try FileManager.default.createDirectory(at: markdown.deletingLastPathComponent(), withIntermediateDirectories: true)
      try Data(Report.markdown(results).utf8).write(to: markdown, options: .atomic)
    }
  }

  /// This program, which is also every process that a run starts.
  static func executable() -> URL {
    Bundle.main.executableURL ?? URL(filePath: CommandLine.arguments[0]).standardizedFileURL
  }

  // MARK: compare and report

  static func compare(_ arguments: [String]) throws -> Int32 {
    let options = try Arguments(arguments, flags: ["allow-other-machine"], options: ["slower", "memory", "markdown"])
    guard options.positional.count == 2 else {
      error("compare needs two results files: the new one, then the baseline.")
      return 2
    }
    let current = try BenchResults.load(from: URL(filePath: options.positional[0]))
    let baseline = try BenchResults.load(from: URL(filePath: options.positional[1]))
    let thresholds = Comparison.Thresholds(
      slower: try options.double("slower", default: 5, in: 0...100) / 100, memory: try options.double("memory", default: 10, in: 0...100) / 100)
    let comparison = try Comparison(current: current, baseline: baseline, thresholds: thresholds, allowOtherMachine: options.flag("allow-other-machine"))
    let text = Report.markdown(comparison, thresholds: thresholds)
    print(text)
    if let path = options.value("markdown") { try Data(text.utf8).write(to: URL(filePath: path), options: .atomic) }
    return comparison.raisesAlarm ? 1 : 0
  }

  static func report(_ arguments: [String]) throws -> Int32 {
    let options = try Arguments(arguments, flags: [], options: ["markdown"])
    guard let path = options.positional.first else {
      error("report needs a results file.")
      return 2
    }
    let text = Report.markdown(try BenchResults.load(from: URL(filePath: path)))
    print(text)
    if let path = options.value("markdown") { try Data(text.utf8).write(to: URL(filePath: path), options: .atomic) }
    return 0
  }

  // MARK: The processes of a run

  static func micro(_ arguments: [String]) async throws -> Int32 {
    let options = try Arguments(arguments, flags: [], options: ["output", "filter", "samples", "commit"])
    var benchmarks = try await MicroSuite.benchmarks()
    if let filter = options.value("filter") { benchmarks = benchmarks.filter { $0.name.contains(filter) } }
    var runner = MicroRunner.Options()
    runner.samples = try options.int("samples", default: runner.samples, in: 1...1_000)
    let runs = MicroRunner.run(benchmarks, options: runner) { say("  \($0)") }
    let results = BenchResults(
      machine: .current(), build: BuildInfo(commit: options.value("commit") ?? "unknown", configuration: "release"),
      settings: BenchSettings(size: "full", repetitions: runner.samples, scenarios: ["micro"], clients: ["swirl"], line: "", checkData: ""), runs: runs)
    if let output = options.value("output") { try results.write(to: URL(filePath: output)) } else { print(Report.markdown(results)) }
    return 0
  }

  static func subject(_ arguments: [String]) async throws -> Int32 {
    let options = try Arguments(arguments, flags: [], options: ["plan"])
    guard let path = options.value("plan") else { throw Arguments.Problem.missingValue("plan") }
    return await SubjectProcess.run(plan: try PlanFile.read(SubjectPlan.self, from: path))
  }

  static func swarm(_ arguments: [String]) throws -> Int32 {
    let options = try Arguments(arguments, flags: [], options: ["plan"])
    guard let path = options.value("plan") else { throw Arguments.Problem.missingValue("plan") }
    do {
      try SwarmProcess.run(plan: try PlanFile.read(SwarmPlan.self, from: path))
      return 0
    } catch {
      ChildEvent(.failed, text: String(describing: error)).emit()
      return 1
    }
  }

  // MARK: Phones

  static func library(_ arguments: [String]) async throws -> Int32 {
    let options = try Arguments(arguments, flags: [], options: ["count", "output", "download-dir"])
    let count = try options.int("count", default: 5_000, in: 1...1_000_000)
    guard let output = options.value("output"), let downloads = options.value("download-dir") else {
      error("library needs --output and --download-dir.")
      return 2
    }
    say("Making a library of \(count) transfers")
    try await LibraryExport.make(count: count, output: URL(filePath: output), downloads: URL(filePath: downloads))
    say("Library: \(URL(filePath: output).appending(path: "Library.sqlite").path)")
    return 0
  }

  static func android(_ arguments: [String]) async throws -> Int32 {
    let options = try Arguments(
      arguments, flags: ["blocklist"], options: ["adb", "serial", "library", "launches", "idle", "swipes", "output", "commit", "package"])
    let found = options.value("adb").map { URL(filePath: $0) } ?? Conductor.program("adb")
      ?? ProcessInfo.processInfo.environment["ANDROID_HOME"].map { URL(filePath: $0).appending(path: "platform-tools/adb") }
    guard let adb = found, FileManager.default.isExecutableFile(atPath: adb.path) else {
      error("adb isn't there. Give it with --adb, or set ANDROID_HOME.")
      return 2
    }
    var android = AndroidOptions(adb: adb)
    android.serial = options.value("serial")
    android.library = options.value("library").map { URL(filePath: $0) }
    android.launches = try options.int("launches", default: android.launches, in: 1...100)
    android.swipes = try options.int("swipes", default: android.swipes, in: 1...1_000)
    android.idleSeconds = try options.double("idle", default: android.idleSeconds, in: 5...3_600)
    if let package = options.value("package") { android.package = package }
    android.blocklist = options.flag("blocklist")
    let (machine, runs) = await AndroidMeasurement.run(android) { say($0) }
    let results = BenchResults(
      machine: machine, build: BuildInfo(commit: options.value("commit") ?? "unknown", configuration: "app"),
      settings: BenchSettings(size: "android", repetitions: android.launches, scenarios: runs.map(\.scenario), clients: ["swirl"], line: "", checkData: ""),
      runs: runs)
    let output = URL(filePath: options.value("output") ?? "android.json")
    try results.write(to: output)
    print(Report.markdown(results))
    if runs.contains(where: { $0.failure != nil }) { return 3 }
    return results.missedTargets.isEmpty ? 0 : 4
  }
}

extension Data {
  /// Adds to the end of a file, which has to be there.
  func append(to url: URL) throws {
    let handle = try FileHandle(forWritingTo: url)
    defer { try? handle.close() }
    try handle.seekToEnd()
    try handle.write(contentsOf: self)
  }
}
