import Foundation

/// The built-in driver: it replays a target's corpus and then changes inputs at random, the same way for the same seed,
/// with coverage feedback where the build has it. It takes libFuzzer's flags, so that one command line works for both.
///
/// It's also what libFuzzer's entry points use, in a build with SWIRL_LIBFUZZER.
public enum FuzzDriver {
  struct Options {
    var target: String?
    var paths: [String] = []
    var runs = -1
    var maxTotalTime = 0
    var seed: UInt64 = 1
    var maxLength: Int?
    var timeout: Int?
    var memoryLimitMB = 2048
    var artifactPrefix = ""
    var dictionaries: [String] = []
    var list = false
    var check: String?
    var exportCorpus: String?
    var statsFile: String?
    var summarize: String?
    var help = false
    /// libFuzzer's own flags, which mean nothing here.
    var ignored: [String] = []

    init(_ arguments: [String], environment: [String: String]) {
      target = environment["SWIRL_FUZZ_TARGET"]
      for argument in arguments {
        func value(_ prefix: String) -> String? { argument.hasPrefix(prefix) ? String(argument.dropFirst(prefix.count)) : nil }
        if let name = value("--target=") {
          target = name
        } else if argument == "--list" {
          list = true
        } else if let folder = value("--check=") {
          check = folder
        } else if let folder = value("--export-corpus=") {
          exportCorpus = folder
        } else if let file = value("--stats=") {
          statsFile = file
        } else if let file = value("--summarize=") {
          summarize = file
        } else if argument == "--help" || argument == "-help=1" {
          help = true
        } else if let number = value("-runs=") {
          runs = Int(number) ?? runs
        } else if let number = value("-max_total_time=") {
          maxTotalTime = Int(number) ?? maxTotalTime
        } else if let number = value("-seed=") {
          seed = UInt64(number) ?? seed
        } else if let number = value("-max_len=") {
          maxLength = Int(number)
        } else if let number = value("-timeout=") {
          timeout = Int(number)
        } else if let number = value("-rss_limit_mb=") {
          memoryLimitMB = Int(number) ?? memoryLimitMB
        } else if let prefix = value("-artifact_prefix=") {
          artifactPrefix = prefix
        } else if let file = value("-dict=") {
          dictionaries.append(file)
        } else if argument.hasPrefix("-") {
          ignored.append(argument)
        } else {
          paths.append(argument)
        }
      }
    }
  }

  static let usage = """
    Usage: swirl-fuzz --target=<name> [flags] [corpus folders or input files]

      --list                    the targets: name, area, kind, longest input
      --target=<name>           which one (or SWIRL_FUZZ_TARGET)
      --export-corpus=<folder>  writes its seeds and the given folders' inputs there, for libFuzzer, and stops
      --check=<Fuzz folder>     checks that every corpus, regression and dictionary belongs to a target
      --stats=<file>            adds a line of JSON about the run to the file
      --summarize=<file>        a table of what such files say: hours per target, and how long since a finding

      -runs=N                   changed inputs to try; -1 (the standard) for no limit, 0 to replay only
      -max_total_time=S         stops after S seconds
      -seed=N                   the same seed tries the same inputs (standard 1; 0 picks one)
      -max_len=N  -timeout=S  -rss_limit_mb=N  -artifact_prefix=P  -dict=F    as in libFuzzer

    Folders are read, and new inputs that reach new code go into the first one. Files alone are each run once.
    """

  public static func main(_ targets: [FuzzTarget]) -> Never {
    let options = Options(Array(CommandLine.arguments.dropFirst()), environment: ProcessInfo.processInfo.environment)
    if options.help {
      print(usage)
      exit(0)
    }
    if options.list {
      list(targets)
      exit(0)
    }
    if let folder = options.check { exit(check(URL(filePath: folder), targets) ? 0 : 1) }
    if let file = options.summarize { exit(summarize(file) ? 0 : 1) }
    let target = find(options.target, in: targets)
    if let folder = options.exportCorpus { export(target, options, to: URL(filePath: folder)) }
    run(target, options)
  }

  // MARK: libFuzzer

  nonisolated(unsafe) private static var selected: FuzzTarget?

  /// For `LLVMFuzzerInitialize`: chooses the target, and answers `--list` and `--export-corpus` without fuzzing.
  public static func prepareForLibFuzzer(_ targets: [FuzzTarget]) {
    let options = Options(Array(CommandLine.arguments.dropFirst()), environment: ProcessInfo.processInfo.environment)
    if options.list {
      list(targets)
      exit(0)
    }
    let target = find(options.target, in: targets)
    if let folder = options.exportCorpus { export(target, options, to: URL(filePath: folder)) }
    selected = target
  }

  /// For `LLVMFuzzerTestOneInput`. A broken promise ends the program, so that libFuzzer keeps the input.
  public static func runForLibFuzzer(_ bytes: UnsafePointer<UInt8>?, _ count: Int) -> Int32 {
    guard let target = selected else { return -1 }
    let input = bytes.map { Data(bytes: $0, count: min(count, target.maxLength)) } ?? Data()
    if case .failure(let error) = target.execute(input) {
      FileHandle.standardError.write(Data("\n==swirl-fuzz== \(target.name): \(error)\n".utf8))
      abort()
    }
    return 0
  }

  // MARK: Running

  private static func say(_ text: String) { FileHandle.standardError.write(Data("==swirl-fuzz== \(text)\n".utf8)) }

  private static func find(_ name: String?, in targets: [FuzzTarget]) -> FuzzTarget {
    if let name, let target = targets.first(where: { $0.name == name }) { return target }
    say(name.map { "there's no target called “\($0)”" } ?? "which target? Use --target=<name>")
    list(targets)
    exit(2)
  }

  private static func run(_ target: FuzzTarget, _ options: Options) -> Never {
    let maxLength = max(options.maxLength ?? target.maxLength, 1)
    for flag in options.ignored { say("\(flag) is libFuzzer's, and the built-in driver goes without it") }
    var dictionary: [[UInt8]] = []
    for file in options.dictionaries {
      guard let words = try? FuzzDictionary.load(file) else {
        say("can't read the dictionary \(file)")
        exit(2)
      }
      dictionary += words
    }
    CrashGuard.install(
      capacity: maxLength, prefix: options.artifactPrefix, timeoutSeconds: options.timeout ?? target.timeoutSeconds,
      memoryLimitMB: options.memoryLimitMB)

    let directories = options.paths.filter(CorpusFiles.isDirectory)
    let files = options.paths.filter { !CorpusFiles.isDirectory($0) }
    if !files.isEmpty, directories.isEmpty {
      var none: Coverage.Map?
      for file in files {
        guard let data = FileManager.default.contents(atPath: file) else {
          say("can't read \(file)")
          exit(2)
        }
        say("\(target.name): running \(file), \(data.count) bytes")
        execute(target, Array(data.prefix(maxLength)), coverage: &none)
      }
      say("\(target.name): \(files.count) inputs ran, and nothing broke")
      exit(0)
    }

    var corpus = Corpus()
    for seed in target.seeds() { corpus.add(Array(seed.prefix(maxLength))) }
    for directory in directories {
      for url in CorpusFiles.files(in: URL(filePath: directory)) {
        if let data = try? Data(contentsOf: url) { corpus.add(Array(data.prefix(maxLength))) }
      }
    }
    if corpus.count == 0 { corpus.add([]) }
    let output = directories.first.map { URL(filePath: $0) }
    let seed = options.seed != 0 ? options.seed : UInt64(Date().timeIntervalSince1970 * 1_000)
    var coverage: Coverage.Map? = Coverage.isAvailable && target.usesCoverage ? Coverage.Map() : nil
    let feedback = coverage == nil ? "without coverage feedback" : "with \(Coverage.counterCount) coverage counters"
    say("\(target.name): \(corpus.count) inputs to start with, seed \(seed), \(feedback)")

    let started = Date()
    for input in corpus.inputs { execute(target, input, coverage: &coverage) }
    say("\(target.name): replayed \(corpus.count) inputs, \(coverage?.features ?? 0) features")

    var mutator = Mutator(seed: seed, dictionary: dictionary, maxLength: maxLength)
    let deadline = options.maxTotalTime > 0 ? started.addingTimeInterval(TimeInterval(options.maxTotalTime)) : nil
    var runs = 0, added = 0, lastReport = Date()
    while options.runs < 0 || runs < options.runs {
      if let deadline, Date() >= deadline { break }
      let base = corpus.pick(&mutator.random)
      let other = corpus.pick(&mutator.random)
      let input = mutator.mutate(base, crossingWith: other)
      runs += 1
      if execute(target, input, coverage: &coverage) > 0, corpus.add(input) {
        added += 1
        if let output { CorpusFiles.write(input, into: output) }
      }
      if Date().timeIntervalSince(lastReport) >= 15 {
        lastReport = Date()
        let rate = Int(Double(runs) / max(lastReport.timeIntervalSince(started), 0.001))
        say("\(target.name): \(runs) runs, \(rate)/s, \(corpus.count) inputs, \(coverage?.features ?? 0) features")
      }
    }
    let seconds = Date().timeIntervalSince(started)
    say(
      "\(target.name): \(runs) changed inputs in \(Int(seconds)) s (\(Int(Double(runs) / max(seconds, 0.001)))/s), \(corpus.count) inputs, "
        + "\(added) new, \(coverage?.features ?? 0) features, and nothing broke")
    if let file = options.statsFile {
      let record: [String: Any] = [
        "target": target.name, "area": target.area, "seed": seed, "runs": runs, "seconds": seconds, "corpus": corpus.count, "added": added,
        "features": coverage?.features ?? 0, "date": ISO8601DateFormatter().string(from: Date()),
      ]
      append(record, to: file)
    }
    exit(0)
  }

  /// Runs one input and returns how many of its features are new.
  @discardableResult
  private static func execute(_ target: FuzzTarget, _ input: [UInt8], coverage: inout Coverage.Map?) -> Int {
    CrashGuard.arm(input)
    if coverage != nil { Coverage.reset() }
    let result = target.execute(Data(input))
    let new = coverage?.collect() ?? 0
    CrashGuard.disarm()
    if case .failure(let error) = result { CrashGuard.fail(target.name, String(describing: error)) }
    return new
  }

  // MARK: Everything else

  private static func list(_ targets: [FuzzTarget]) {
    for target in targets {
      let kind: String =
        switch target.body {
        case .parser: "parser"
        case .exchange(let isolated, _): isolated ? "exchange-isolated" : "exchange"
        }
      print("\(target.name)\t\(target.area)\t\(kind)\t\(target.maxLength)")
    }
  }

  private static func export(_ target: FuzzTarget, _ options: Options, to folder: URL) -> Never {
    var corpus = Corpus()
    for seed in target.seeds() { corpus.add(Array(seed.prefix(target.maxLength))) }
    for path in options.paths where CorpusFiles.isDirectory(path) {
      for url in CorpusFiles.files(in: URL(filePath: path)) {
        if let data = try? Data(contentsOf: url) { corpus.add(Array(data.prefix(target.maxLength))) }
      }
    }
    for input in corpus.inputs { CorpusFiles.write(input, into: folder) }
    say("\(target.name): \(corpus.count) inputs in \(folder.path)")
    exit(0)
  }

  /// Every folder of inputs and every dictionary has to belong to a target, so that none is forgotten after a rename.
  private static func check(_ folder: URL, _ targets: [FuzzTarget]) -> Bool {
    var problems: [String] = []
    let names = Set(targets.map(\.name))
    if names.count != targets.count { problems.append("two targets have the same name") }
    let manager = FileManager.default
    for part in ["Corpus", "Regressions"] {
      let base = folder.appending(path: part)
      for entry in (try? manager.contentsOfDirectory(atPath: base.path)) ?? [] where !entry.hasPrefix(".") {
        if !CorpusFiles.isDirectory(base.appending(path: entry).path) {
          problems.append("\(part)/\(entry) isn't in a target's folder")
        } else if !names.contains(entry) {
          problems.append("\(part)/\(entry) belongs to no target")
        }
      }
    }
    for entry in (try? manager.contentsOfDirectory(atPath: folder.appending(path: "Dictionaries").path)) ?? [] where !entry.hasPrefix(".") {
      if !entry.hasSuffix(".dict") || !names.contains(String(entry.dropLast(5))) { problems.append("Dictionaries/\(entry) belongs to no target") }
    }
    for problem in problems { say(problem) }
    if problems.isEmpty { say("\(targets.count) targets, and every folder belongs to one") }
    return problems.isEmpty
  }

  private static func append(_ record: [String: Any], to file: String) {
    guard var line = try? JSONSerialization.data(withJSONObject: record, options: [.sortedKeys]) else { return }
    line.append(0x0A)
    if !FileManager.default.fileExists(atPath: file) { FileManager.default.createFile(atPath: file, contents: nil) }
    guard let handle = FileHandle(forWritingAtPath: file) else { return }
    defer { try? handle.close() }
    _ = try? handle.seekToEnd()
    try? handle.write(contentsOf: line)
  }

  /// Adds up the lines that runs left in a stats file. A line with `"finding": true` marks a run that broke something.
  private static func summarize(_ file: String) -> Bool {
    guard let text = try? String(contentsOf: URL(filePath: file), encoding: .utf8) else {
      say("can't read \(file)")
      return false
    }
    struct Total {
      var seconds = 0.0, runs = 0, sinceFinding = 0.0, findings = 0, features = 0, corpus = 0
    }
    var totals: [String: Total] = [:]
    for line in text.split(whereSeparator: \.isNewline) {
      guard let record = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any], let target = record["target"] as? String else {
        continue
      }
      var total = totals[target] ?? Total()
      if record["finding"] as? Bool == true {
        total.findings += 1
        total.sinceFinding = 0
      } else {
        let seconds = (record["seconds"] as? NSNumber)?.doubleValue ?? 0
        total.seconds += seconds
        total.sinceFinding += seconds
        total.runs += (record["runs"] as? NSNumber)?.intValue ?? 0
        total.features = (record["features"] as? NSNumber)?.intValue ?? total.features
        total.corpus = (record["corpus"] as? NSNumber)?.intValue ?? total.corpus
      }
      totals[target] = total
    }
    print("| Target | Hours | Changed inputs | Hours since a finding | Findings | Features | Inputs kept |")
    print("| --- | ---: | ---: | ---: | ---: | ---: | ---: |")
    for (target, total) in totals.sorted(by: { $0.key < $1.key }) {
      let hours = String(format: "%.1f", total.seconds / 3600), since = String(format: "%.1f", total.sinceFinding / 3600)
      let mark = total.sinceFinding >= 24 * 3600 ? " ✓" : ""
      print("| \(target) | \(hours) | \(total.runs) | \(since)\(mark) | \(total.findings) | \(total.features) | \(total.corpus) |")
    }
    return true
  }
}
