import Foundation

/// The containers, through Docker's command line (Docker Desktop, OrbStack or Colima on a Mac; Docker on Linux).
public struct Docker: Sendable {
  public static let project = "swirl-interop"
  /// The network's name as Docker knows it, for containers that the driver starts itself.
  public static let network = "\(project)_interop"
  /// The home network behind the first router, where Swirl goes for holepunching.
  public static let homeNetwork = "\(project)_home1"
  /// The profiles that `interop run --placement network` starts: the routers, for holepunching.
  public static let networkProfiles = ["routers"]

  public let composeFile: URL
  public let workFolder: URL
  public let contentFolder: URL

  public init(composeFile: URL, workFolder: URL, contentFolder: URL) {
    self.composeFile = composeFile
    self.workFolder = workFolder
    self.contentFolder = contentFolder
  }

  /// Files written in the containers belong to whoever runs the driver, so the driver can check and delete them.
  var environment: [String: String] { ["INTEROP_UID": String(getuid()), "INTEROP_GID": String(getgid())] }

  @discardableResult
  func compose(_ arguments: [String], timeout: Duration = .seconds(600)) async throws -> String {
    try await Command.check(
      ["docker", "compose", "--project-name", Self.project, "--file", composeFile.path] + arguments, environment: environment,
      timeout: timeout)
  }

  /// Builds what's made here, pulls the rest by digest, and starts everything.
  public func up(profiles: [String] = []) async throws {
    try FileManager.default.createDirectory(at: workFolder, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: contentFolder, withIntermediateDirectories: true)
    let profileArguments = profiles.flatMap { ["--profile", $0] }
    try await compose(profileArguments + ["build", "--pull"], timeout: .seconds(3600))
    try await compose(profileArguments + ["up", "--detach", "--remove-orphans", "--force-recreate"], timeout: .seconds(1200))
  }

  public func down() async throws {
    try await compose(["--profile", "proxy", "--profile", "routers", "down", "--volumes", "--remove-orphans"], timeout: .seconds(300))
  }

  /// Runs a command in a running service.
  @discardableResult
  public func exec(_ service: String, _ command: [String], timeout: Duration = .seconds(60)) async throws -> String {
    try await compose(["exec", "-T", service] + command, timeout: timeout)
  }

  public func logs(_ service: String, tail: Int = 200) async -> String {
    (try? await compose(["logs", "--no-color", "--tail", String(tail), service], timeout: .seconds(60))) ?? ""
  }

  /// The image of every running service, with its digest: what was really tested.
  public func images() async throws -> [String: String] {
    let output = try await compose(["images", "--format", "json"], timeout: .seconds(60))
    var images: [String: String] = [:]
    // Newer versions print one array, older ones one object per line.
    let objects: [[String: Any]]
    if let array = try? JSONSerialization.jsonObject(with: Data(output.utf8)) as? [[String: Any]] {
      objects = array
    } else {
      objects = output.split(separator: "\n").compactMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }
    }
    for object in objects {
      guard let service = JSON.string(object["ContainerName"] ?? object["Service"]) else { continue }
      let repository = JSON.string(object["Repository"]) ?? "?"
      let tag = JSON.string(object["Tag"]) ?? ""
      let id = JSON.string(object["ID"]) ?? ""
      images[service] = "\(repository):\(tag) \(id)"
    }
    return images
  }

  /// Checks that nothing inside can reach the public network: a container on the interop network must fail to connect out.
  /// It asks names of nobody, as the clients do (compose.yaml), and returns a warning when public names can still be looked
  /// up, which means that Docker answers such questions some other way.
  public func proveIsolation() async throws -> String? {
    let script = """
      import socket, sys
      for host in ("1.1.1.1", "8.8.8.8", "2606:4700:4700::1111"):
          try:
              socket.create_connection((host, 53), timeout=5)
              sys.exit("reached " + host)
          except OSError:
              pass
      try:
          socket.getaddrinfo("example.com", 80)
          print("closed, but public names resolve")
      except OSError:
          print("closed")
      """
    let probe = try await Command.run(
      [
        "docker", "run", "--rm", "--network", Self.network, "--dns", Addresses.nowhereV4, "--entrypoint", "python3", "swirl-interop/relay:local",
        "-c", script,
      ],
      timeout: .seconds(90))
    guard probe.status == 0, probe.output.contains("closed") else {
      throw InteropError.setup("The interop network reaches the public network: \(probe.errors) \(probe.output)")
    }
    return probe.output.contains("resolve") ? "Containers on the interop network can look up public names, though they can't reach them." : nil
  }

  /// Applies a line to a client's side, through the shaper that shares its network.
  public func shape(_ kind: ClientKind, _ line: Line) async throws {
    for command in Lines.commands(for: line) {
      let result = try await Command.run(
        ["docker", "compose", "--project-name", Self.project, "--file", composeFile.path, "exec", "-T", Addresses.linkService(kind)] + command,
        environment: environment, timeout: .seconds(30))
      // Taking away what isn't there fails, and that's fine.
      if result.status != 0, !command.contains("del") {
        throw InteropError.setup("\(command.joined(separator: " ")) failed: \(result.errors)")
      }
    }
  }
}
