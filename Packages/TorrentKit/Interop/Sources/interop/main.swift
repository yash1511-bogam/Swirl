import Foundation
import InteropKit

// A peer that goes away, or swirl-node, mustn't end the driver with SIGPIPE: writing then fails like any other error.
signal(SIGPIPE, SIG_IGN)

enum Help {
  static let usage = """
  Tests Swirl's engine against other BitTorrent clients in a closed network of containers.

  interop up [--profile proxy|routers]...   Builds and starts the network, and checks that it's closed.
  interop down                              Stops it and removes what it made.
  interop list [--set quick|nightly] [--placement host|network]
                                            Every cell of a set, and why some aren't run.
  interop run [--set quick|nightly] [--client NAME,...] [--filter TEXT] [--placement host|network]
              [--no-sandbox] [--keep] [--no-up] [--docs]
                                            Runs the cells and writes results.json and results.md in build/results.
                                            --docs also updates Docs/COMPATIBILITY.md. Fails if a cell fails.
  interop report [--results FILE]... [--docs]
                                            Writes the tables again from a run's results, or from parts of one run.

  Options: --root DIR (Packages/TorrentKit/Interop, found from here by default), --node FILE (swirl-node, next to this
  program by default), --image NAME (swirl-node's image for --placement network, the default on Linux). Inside the
  network, `run` also starts the routers, and puts Swirl behind the first one for holepunching.
  """
}

struct Arguments {
  var command: String
  var values: [String: [String]] = [:]
  var flags: Set<String> = []

  init(_ arguments: [String]) throws {
    guard let first = arguments.first, !first.hasPrefix("-") else { throw InteropError.setup(Help.usage) }
    command = first
    var index = 1
    let takesValue: Set<String> = ["--set", "--client", "--filter", "--placement", "--profile", "--results", "--root", "--node", "--image"]
    while index < arguments.count {
      let argument = arguments[index]
      if takesValue.contains(argument) {
        guard index + 1 < arguments.count else { throw InteropError.setup("\(argument) needs a value") }
        values[argument, default: []].append(arguments[index + 1])
        index += 2
      } else if argument.hasPrefix("--") {
        flags.insert(argument)
        index += 1
      } else {
        throw InteropError.setup("Unknown argument \(argument)\n\n\(Help.usage)")
      }
    }
  }

  func value(_ name: String) -> String? { values[name]?.last }
}

func findRoot(_ given: String?) throws -> URL {
  if let given { return URL(filePath: given).standardizedFileURL }
  var directory = URL(filePath: FileManager.default.currentDirectoryPath).standardizedFileURL
  for _ in 0..<6 {
    for candidate in [directory, directory.appending(path: "Packages/TorrentKit/Interop"), directory.appending(path: "Interop")] {
      if FileManager.default.fileExists(atPath: candidate.appending(path: "Network/compose.yaml").path) { return candidate }
    }
    directory = directory.deletingLastPathComponent()
  }
  throw InteropError.setup("Can't find Packages/TorrentKit/Interop from here; give it with --root")
}

func say(_ line: String) {
  let stamp = Date().formatted(.iso8601.time(includingFractionalSeconds: false))
  try? FileHandle.standardError.write(contentsOf: Data("[\(stamp)] \(line)\n".utf8))
}

func docsURL(_ root: URL) -> URL { root.appending(path: "../../../Docs/COMPATIBILITY.md").standardizedFileURL }

func writeDocs(_ run: RunResult, root: URL) throws {
  let url = docsURL(root)
  let document = try String(contentsOf: url, encoding: .utf8)
  try Report.replaceGenerated(in: document, with: Report.compatibility(run)).write(to: url, atomically: true, encoding: .utf8)
  say("Updated \(url.path)")
}

func parseSet(_ text: String?) throws -> TestSet {
  guard let text else { return .quick }
  guard let set = TestSet(rawValue: text) else { throw InteropError.setup("--set is quick or nightly") }
  return set
}

func parsePlacement(_ text: String?) throws -> Placement {
  guard let text else {
    #if os(macOS)
    return .host
    #else
    return .network
    #endif
  }
  guard let placement = Placement(rawValue: text) else { throw InteropError.setup("--placement is host or network") }
  return placement
}

func runInterop() async -> Int32 {
  do {
    let arguments = try Arguments(Array(CommandLine.arguments.dropFirst()))
    let root = try findRoot(arguments.value("--root"))
    let executable = (Bundle.main.executableURL ?? URL(filePath: CommandLine.arguments[0])).standardizedFileURL
    let node = arguments.value("--node").map { URL(filePath: $0) } ?? executable.deletingLastPathComponent().appending(path: "swirl-node")
    let clients = try (arguments.value("--client")?.split(separator: ",").map { name in
      guard let kind = ClientKind(rawValue: String(name)) else { throw InteropError.setup("No client named \(name)") }
      return kind
    }) ?? ClientKind.allCases
    let options = RunOptions(
      set: try parseSet(arguments.value("--set")), clients: clients, filter: arguments.value("--filter"),
      placement: try parsePlacement(arguments.value("--placement")), sandbox: !arguments.flags.contains("--no-sandbox"),
      keepWork: arguments.flags.contains("--keep"), nodeExecutable: node,
      swirlImage: arguments.value("--image") ?? "swirl-interop/swirl:local", root: root)
    let harness = Harness(options: options, log: { say($0) })

    switch arguments.command {
    case "up":
      try await harness.docker.up(profiles: arguments.values["--profile"] ?? [])
      try await harness.gateway.waitUntilReady(timeout: .seconds(120))
      if let warning = try await harness.docker.proveIsolation() { say(warning) }
      say("The network is up and closed. The gateway answers on 127.0.0.1:\(Addresses.controlPort).")
    case "down":
      try await harness.docker.down()
    case "list":
      for cell in harness.cells() {
        let skip = Capabilities.skip(cell, placement: options.placement)
        print("\(cell.id)\t\(cell.expectsFailure ? "must fail" : "")\t\(skip.map { "\($0.kind.rawValue): \($0.reason)" } ?? "runs")")
      }
    case "run":
      if !arguments.flags.contains("--no-up") {
        say("Starting the network")
        // Inside the network, the routers too: holepunching puts Swirl behind one of them. The proxies for the cells that use one.
        let proxies = harness.cells().contains { $0.proxy != nil && Capabilities.skip($0, placement: options.placement) == nil } ? ["proxy"] : []
        try await harness.docker.up(profiles: (options.placement == .network ? Docker.networkProfiles : []) + proxies)
      }
      if options.placement == .network {
        say("Building swirl-node's image")
        try await Command.check(
          [
            "docker", "build", "--file", root.appending(path: "Network/images/swirl/Dockerfile").path, "--tag", options.swirlImage,
            root.deletingLastPathComponent().path,
          ], timeout: .seconds(3600))
      }
      let run = try await harness.run()
      let stamp = run.started.formatted(.iso8601.year().month().day().time(includingFractionalSeconds: false).timeSeparator(.omitted))
      let folder = options.build.appending(path: "results").appending(path: stamp)
      try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
      try run.save(to: folder.appending(path: "results.json"))
      try Report.markdown(run).write(to: folder.appending(path: "results.md"), atomically: true, encoding: .utf8)
      try run.save(to: options.build.appending(path: "results/latest.json"))
      if arguments.flags.contains("--docs") { try writeDocs(run, root: root) }
      say("\(run.count(.passed)) passed, \(run.count(.failed)) failed, \(run.count(.caught)) caught, \(run.count(.missed)) missed, \(run.count(.skipped)) not run")
      say("Results: \(folder.path)")
      return run.failed ? 1 : 0
    case "report":
      // Several results are parts of one run, such as the nightly jobs on Linux, one for each client.
      let sources = (arguments.values["--results"] ?? []).map { URL(filePath: $0) }
      let run = try RunResult.merged(
        try (sources.isEmpty ? [options.build.appending(path: "results/latest.json")] : sources).map { try RunResult.load(from: $0) })
      print(Report.markdown(run))
      if arguments.flags.contains("--docs") { try writeDocs(run, root: root) }
    default:
      throw InteropError.setup(Help.usage)
    }
    return 0
  } catch {
    say(String(describing: error))
    return 2
  }
}

exit(await runInterop())
