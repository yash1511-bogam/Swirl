import Foundation

/// How `swirl-node` is started. The rest of the driver doesn't care which.
public enum SwirlLaunch: Sendable {
  /// A process on this computer. `sandboxed` keeps it to the loopback, where the gateway's ports are, when macOS can.
  case host(executable: URL, sandboxed: Bool)
  /// A container in the network, with the lane's addresses, at the cell's place there.
  case network(image: String, lane: Int, workFolder: URL, site: NodeSite)
}

/// Where Swirl's container is in the network.
public enum NodeSite: String, Sendable, Codable, CaseIterable {
  /// On the interop network with the lane's addresses, like the other clients.
  case open
  /// The same without its IPv4 address, so that every peer it finds, and every node of its DHT, came over IPv6.
  case ipv6Only = "ipv6-only"
  /// Behind the first router, which lets nothing in that wasn't asked for, as at home: for holepunching.
  case behindRouter = "behind-router"

  /// What changes in the container's network before the engine starts, as a shell command, or nil for nothing. It runs in a
  /// container of its own that shares the network, so that Swirl's needs no rights to change it.
  public var arrangement: String? {
    switch self {
    case .open: nil
    case .ipv6Only: "ip -4 address flush dev eth0"
    // The home network has no other way out than the router.
    case .behindRouter: "ip route replace default via \(Addresses.router1LAN)"
    }
  }
}

/// Swirl's engine in a process of its own, driven through `NodeProtocol`.
public actor SwirlNodeClient {
  let process: Unchecked<Process>
  let input: Unchecked<FileHandle>
  var waiting: [Int: CheckedContinuation<NodeResponse, any Error>] = [:]
  var nextID = 1
  var ended = false
  /// What the process said besides messages, such as a crash: the newest lines.
  var log: [String] = []

  /// Only the loopback, and no name lookups: Swirl can't reach anything but the gateway's published ports, whatever it
  /// tries (the DHT's routers have names). Later rules win.
  static let sandboxProfile = """
    (version 1)
    (allow default)
    (deny network-outbound)
    (allow network-outbound (remote ip "localhost:*"))
    (allow network-outbound (remote unix-socket))
    (deny network-outbound (remote unix-socket (path-literal "/private/var/run/mDNSResponder")))
    """
  static let sandboxExec = "/usr/bin/sandbox-exec"

  init(process: Process, input: FileHandle) {
    self.process = Unchecked(process)
    self.input = Unchecked(input)
  }

  /// Starts the engine's process. `sandboxed` is ignored where there's no sandbox, and the answer says whether it applied.
  public static func launch(_ launch: SwirlLaunch) async throws -> (client: SwirlNodeClient, sandboxed: Bool) {
    let process = Process()
    var environment = ProcessInfo.processInfo.environment
    // Traces go to standard output, where they'd be mixed with the messages.
    environment["SWIRL_TRACE"] = nil
    process.environment = environment
    var sandboxed = false
    switch launch {
    case .host(let executable, let wantsSandbox):
      guard FileManager.default.isExecutableFile(atPath: executable.path) else {
        throw InteropError.setup("\(executable.path) is missing. Build it first: swift build -c release")
      }
      if wantsSandbox, FileManager.default.isExecutableFile(atPath: sandboxExec) {
        process.executableURL = URL(filePath: sandboxExec)
        process.arguments = ["-p", sandboxProfile, executable.path]
        sandboxed = true
      } else {
        process.executableURL = executable
      }
    case .network(let image, let lane, let workFolder, let site):
      let inside = Addresses.swirlInside(lane)
      let name = containerName(lane)
      // One that's left from a run that was cut short would hold the name and the addresses.
      _ = try? await Command.run(["docker", "rm", "--force", name], timeout: .seconds(60))
      let place =
        site == .behindRouter
        ? ["--network", Docker.homeNetwork, "--ip", Addresses.swirlBehindRouter(lane)]
        : ["--network", Docker.network, "--ip", inside.v4, "--ip6", inside.v6]
      process.executableURL = URL(filePath: "/usr/bin/env")
      // Names are asked of nobody, as the clients' are (compose.yaml), so that none of the engine's questions leaves.
      process.arguments =
        ["docker", "run", "--rm", "--interactive", "--name", name, "--dns", Addresses.nowhereV4] + place + [
          "--user", "\(getuid()):\(getgid())", "--volume", "\(workFolder.path):/work", image,
        ]
    }
    let input = Pipe()
    let output = Pipe()
    process.standardInput = input
    process.standardOutput = output
    process.standardError = output
    // Unbounded: an answer must never be dropped, and without traces the engine says little else.
    let (lines, continuation) = AsyncStream<String>.makeStream(bufferingPolicy: .unbounded)
    try process.run()
    let client = SwirlNodeClient(process: process, input: input.fileHandleForWriting)
    let reading = Unchecked(output.fileHandleForReading)
    let reader = Thread {
      var buffer = Data()
      while true {
        let chunk = reading.value.availableData
        if chunk.isEmpty { break }
        buffer.append(chunk)
        while let newline = buffer.firstIndex(of: 0x0A) {
          continuation.yield(String(decoding: buffer[buffer.startIndex..<newline], as: UTF8.self))
          buffer.removeSubrange(buffer.startIndex...newline)
        }
        // A line this long isn't a message; it's dropped rather than kept growing.
        if buffer.count > NodeProtocol.maximumLine { buffer.removeAll() }
      }
      continuation.finish()
    }
    reader.start()
    Task {
      for await line in lines { await client.received(line) }
      await client.finished()
    }
    if case .network(_, let lane, _, let site) = launch, let arrangement = site.arrangement {
      do {
        try await arrange(containerName(lane), arrangement)
      } catch {
        // Why the container didn't run, such as a network that isn't there, is in what docker said.
        let said = await client.recentLog.suffix(3).joined(separator: " | ")
        await client.close()
        throw InteropError.setup("\(error)\(said.isEmpty ? "" : "; swirl-node: \(said)")")
      }
    }
    return (client, sandboxed)
  }

  /// The container of a lane's engine.
  static func containerName(_ lane: Int) -> String { "swirl-interop-lane-\(lane)" }

  /// Runs `command` in the network of the lane's container as soon as that runs, with the line shaper's image, which has
  /// `ip` and may change the network. The engine hasn't started then: the driver starts it afterwards.
  static func arrange(_ container: String, _ command: String) async throws {
    let deadline = ContinuousClock.now + .seconds(90)
    var last = ""
    while ContinuousClock.now < deadline {
      let result = try await Command.run(
        [
          "docker", "run", "--rm", "--network", "container:\(container)", "--cap-add", "NET_ADMIN", "--entrypoint", "/bin/sh",
          "swirl-interop/link:local", "-c", command,
        ], timeout: .seconds(60))
      if result.status == 0 { return }
      // Until the container runs, there's no network to join.
      last = result.errors
      try await Task.sleep(for: .milliseconds(500))
    }
    throw InteropError.setup("Couldn't arrange the network of \(container) (\(command)): \(last)")
  }

  func received(_ line: String) {
    if let response = try? NodeProtocol.decode(NodeResponse.self, from: line) {
      waiting.removeValue(forKey: response.id)?.resume(returning: response)
    } else {
      log.append(line)
      if log.count > 200 { log.removeFirst(log.count - 200) }
    }
  }

  func finished() {
    ended = true
    let said = log.suffix(5).joined(separator: " | ")
    for (_, continuation) in waiting {
      continuation.resume(throwing: InteropError.client("swirl-node ended\(said.isEmpty ? "" : ": \(said)")"))
    }
    waiting.removeAll()
  }

  func expire(_ id: Int, _ command: NodeRequest.Command) {
    waiting.removeValue(forKey: id)?.resume(throwing: InteropError.timedOut("swirl-node \(command.rawValue)"))
  }

  /// Sends a request and waits for its answer. An answer with an error becomes one.
  @discardableResult
  public func send(_ request: NodeRequest, timeout: Duration = .seconds(60)) async throws -> NodeResponse {
    guard !ended else { throw InteropError.client("swirl-node isn't running") }
    var request = request
    request.id = nextID
    nextID += 1
    let line = try NodeProtocol.encode(request) + "\n"
    let id = request.id
    let command = request.command
    let timer = Task { [weak self] in
      guard (try? await Task.sleep(for: timeout)) != nil else { return }
      await self?.expire(id, command)
    }
    defer { timer.cancel() }
    let response = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<NodeResponse, any Error>) in
      waiting[id] = continuation
      do {
        try input.value.write(contentsOf: Data(line.utf8))
      } catch {
        waiting[id] = nil
        continuation.resume(throwing: InteropError.client("swirl-node doesn't listen: \(error)"))
      }
    }
    if let error = response.error { throw InteropError.client("Swirl: \(error)") }
    return response
  }

  /// Shuts the engine down, and makes sure the process is gone.
  public func close() async {
    if !ended {
      _ = try? await send(NodeRequest(id: 0, command: .shutdown), timeout: .seconds(20))
    }
    try? input.value.close()
    for _ in 0..<100 where process.value.isRunning { try? await Task.sleep(for: .milliseconds(100)) }
    if process.value.isRunning { process.value.terminate() }
  }

  public var recentLog: [String] { log }
}
