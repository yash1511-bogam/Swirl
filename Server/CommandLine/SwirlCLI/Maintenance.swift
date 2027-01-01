#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif
import Foundation
import RemoteKit
import ServerCore

/// One folder of another device or app, and where it is on the server: `--map <from>=<to>`.
public struct FolderPair: Sendable, Equatable {
  public var from: String
  public var to: String

  public init(from: String, to: String) {
    self.from = from
    self.to = to
  }
}

/// What `swirl backup restore` brings back, and where to.
public struct RestoreRequest: Sendable, Equatable {
  /// A file on the server, an automatic copy by its name, or "latest".
  public var file: String
  /// Of transfers, settings, feeds and connections.
  public var parts: Set<String>
  public var folders: [FolderPair]
  public var fallback: String?
  public var replaces: Bool
  public var fullCheck: Bool
  public var fromInput: Bool

  public init(
    file: String, parts: Set<String> = RestoreRequest.allParts, folders: [FolderPair] = [], fallback: String? = nil, replaces: Bool = false,
    fullCheck: Bool = false, fromInput: Bool = false
  ) {
    self.file = file
    self.parts = parts
    self.folders = folders
    self.fallback = fallback
    self.replaces = replaces
    self.fullCheck = fullCheck
    self.fromInput = fromInput
  }

  public static let allParts: Set<String> = ["transfers", "settings", "feeds", "connections"]
}

/// What `swirl import` moves in from another app.
public struct ImportRequest: Sendable, Equatable {
  /// The other app's folder on the server.
  public var folder: String
  /// The bridge's name of the app, or nil to find it.
  public var client: String?
  public var folders: [FolderPair]
  public var fallback: String?
  public var keepsStates: Bool
  public var fullCheck: Bool
  public var dryRun: Bool

  public init(
    folder: String, client: String? = nil, folders: [FolderPair] = [], fallback: String? = nil, keepsStates: Bool = false, fullCheck: Bool = false,
    dryRun: Bool = false
  ) {
    self.folder = folder
    self.client = client
    self.folders = folders
    self.fallback = fallback
    self.keepsStates = keepsStates
    self.fullCheck = fullCheck
    self.dryRun = dryRun
  }
}

/// `swirl backup`, `swirl import` and `swirl proxy-password`: what the apps' Backups and Privacy pages do, for a server without
/// a screen (Docs/SERVER.md, "The command line"). Files and folders are paths on the server. On the server itself its engine reads
/// and writes them as the server's user, as everything there may; on a paired server (--server) they have to be inside the
/// folders it allows, the computer needs the right to manage it, and what a restore or an import brings back stays inside them.
extension SwirlCommandLine {
  static func maintain(_ invocation: Invocation, connection: any ServerConnection) async throws(Failure) {
    switch invocation.command {
    case .backups: try await listBackups(invocation, connection)
    case .backup(let file, let encrypted, let fromInput): try await backUp(file, encrypted: encrypted, fromInput: fromInput, invocation, connection)
    case .restore(let request): try await restore(request, invocation, connection)
    case .importFrom(let request): try await importTransfers(request, invocation, connection)
    case .proxyPassword(let clear, let fromInput): try await proxyPassword(clear: clear, fromInput: fromInput, invocation, connection)
    default: break
    }
  }

  // MARK: Backups

  static func listBackups(_ invocation: Invocation, _ connection: any ServerConnection) async throws(Failure) {
    let state = try await connection.call("backup.state", [:])
    let copies = (state["copies"]?.arrayValue ?? []).compactMap(\.objectValue)
    let rows = copies.map { copy in
      [name(of: copy["path"]?.stringValue ?? ""), shown(date: copy["date"]?.doubleValue), Format.bytes(Int64(copy["size"]?.intValue ?? 0))]
    }
    // Earlier servers' remote control took out every member named like a password, flags too, so a paired server says it under
    // another name as well.
    let isEncrypted = state["automaticCopiesEncrypted"]?.boolValue ?? state["hasAutomaticPassword"]?.boolValue ?? false
    var lines = [copies.isEmpty ? "No automatic copies yet." : Format.table(["Name", "Made", "Size"], rows, width: width)]
    lines.append("Folder: \(TerminalText.clean(state["folder"]?.stringValue ?? "–"))\(isEncrypted ? ", encrypted with their own password" : "")")
    if let work = state["work"]?["kind"]?.stringValue { lines.append("Under way: \(TerminalText.clean(work))") }
    if let problem = state["automaticProblem"]?.stringValue { lines.append("The last automatic copy failed: \(TerminalText.clean(problem))") }
    show(lines.joined(separator: "\n"), json: state, invocation)
  }

  static func backUp(_ file: String, encrypted: Bool, fromInput: Bool, _ invocation: Invocation, _ connection: any ServerConnection) async throws(Failure) {
    var path = try serverPath(file, invocation)
    if !path.lowercased().hasSuffix(".swirlbackup") { path += ".swirlbackup" }
    var arguments: [String: JSONValue] = ["path": .string(path)]
    // From another computer a backup is always encrypted: remote control refuses one that wouldn't be.
    if encrypted || invocation.server != nil {
      arguments["password"] = try .string(secret("Password for the backup: ", confirm: true, fromInput: fromInput))
    }
    let summary = try await connection.call("backup.create", .object(arguments))
    let transfers = summary["transfers"]?.intValue ?? 0, bytes = Int64(summary["bytes"]?.intValue ?? 0)
    let note = summary["isEncrypted"]?.boolValue == true ? ", encrypted, with the saved passwords" : ", without the saved passwords"
    show("Backed up \(transfers) transfers into \(TerminalText.clean(summary["path"]?.stringValue ?? path)) (\(Format.bytes(bytes))\(note)).", json: summary, invocation)
  }

  static func restore(_ request: RestoreRequest, _ invocation: Invocation, _ connection: any ServerConnection) async throws(Failure) {
    var source: [String: JSONValue]
    if request.file == "latest" {
      let copies = try await connection.call("backup.state", [:])["copies"]?.arrayValue ?? []
      guard let newest = copies.first?["path"]?.stringValue else { throw .refused("The server has no automatic copies yet: swirl backup lists them.") }
      source = ["copy": .string(name(of: newest))]
    } else if !request.file.contains("/"), request.file.hasPrefix(automaticPrefix) {
      source = ["copy": .string(request.file)]
    } else {
      source = try ["path": .string(serverPath(request.file, invocation))]
    }
    var opened: JSONValue?
    do throws(Failure) {
      opened = try await connection.call("backup.open", .object(source))
    } catch {
      guard error.reason == "needsPassword" else { throw error }
    }
    if opened == nil {
      source["password"] = try .string(secret("Password of the backup: ", confirm: false, fromInput: request.fromInput))
      opened = try await connection.call("backup.open", .object(source))
    }
    guard let preview = opened, let token = preview["token"]?.stringValue else { throw .refused("The server didn't open the backup.") }
    var arguments: [String: JSONValue] = [
      "token": .string(token), "replacesExisting": .bool(request.replaces), "check": .string(request.fullCheck ? "full" : "quick"),
    ]
    for part in RestoreRequest.allParts { arguments[part] = .bool(request.parts.contains(part)) }
    let summary: JSONValue
    do throws(Failure) {
      arguments["folders"] = try folders(request.folders, suggested: preview["suggestions"], invocation)
      if let fallback = request.fallback { arguments["fallbackFolder"] = try .string(serverPath(fallback, invocation)) }
      summary = try await connection.call("backup.restore", .object(arguments))
    } catch {
      _ = try? await connection.call("backup.close", ["token": .string(token)])
      throw error
    }
    var lines: [String] = []
    if let report = summary["transfers"] { lines += reportLines(report) }
    if let count = summary["connections"]?.intValue, count > 0 { lines.append("Cloud connections: \(count)") }
    lines += restartLines(summary, onServer: invocation.server == nil)
    show(lines.isEmpty ? "Nothing came back." : lines.joined(separator: "\n"), json: summary, invocation)
  }

  /// What happens to the settings and feeds that a restore or an import left for the engine's next start: the server starts its
  /// engine again for them now (Server's EngineRestart), or a start of it is under way already, which takes them too, or they
  /// wait, with why. A server from before that only says they wait.
  static func restartLines(_ answer: JSONValue, onServer: Bool) -> [String] {
    if answer["restartUnderWay"]?.boolValue == true {
      return [
        "The server is starting its engine again already, after an earlier restore, which puts these settings and feeds in place too. "
          + "Its transfers go on by themselves."
      ]
    }
    if answer["restarts"]?.boolValue == true {
      return ["The server starts its engine again now, which puts the settings and feeds in place. Its transfers go on by themselves."]
    }
    guard answer["needsRestart"]?.boolValue == true else { return [] }
    let why: String? =
      switch answer["restartLater"]?.stringValue ?? "" {
      case "busy": "It doesn't start again now, since it's making a backup, a torrent or another restore, which that would cut off."
      case "stopping": "The server is stopping."
      case "notRunning": "Its engine isn't running now."
      default: nil
      }
    let when =
      onServer
      ? "The settings and feeds come back when the server starts again: systemctl restart swirl, or docker restart swirl."
      : "The settings and feeds come back when Swirl starts again on the server."
    return [why, when].compactMap { $0 }
  }

  /// The name that automatic copies begin with (BackupStore.automaticPrefix), which `backup.open` takes as `copy`.
  static let automaticPrefix = "Swirl Automatic Backup "

  // MARK: Other apps

  static func importTransfers(_ request: ImportRequest, _ invocation: Invocation, _ connection: any ServerConnection) async throws(Failure) {
    let folder = try serverPath(request.folder, invocation)
    var client = request.client
    if client == nil { client = try await connection.call("import.detect", ["folder": .string(folder)])["client"]?.stringValue }
    guard let client else { throw .refused("Swirl doesn't find another app's transfers in \(folder). Name the app with --client.") }
    let scan = try await connection.call("import.scan", ["client": .string(client), "folder": .string(folder)])
    guard let token = scan["token"]?.stringValue else { throw .refused("The server didn't read \(folder).") }
    var options: [String: JSONValue] = [
      "token": .string(token), "categoriesBecomeLabels": true, "keepsStates": .bool(request.keepsStates), "check": .string(request.fullCheck ? "full" : "quick"),
    ]
    do throws(Failure) {
      options["folders"] = try folders(request.folders, suggested: scan["suggestions"], invocation)
      if let fallback = request.fallback { options["fallbackFolder"] = try .string(serverPath(fallback, invocation)) }
      if request.dryRun {
        let items = (try await connection.call("import.preview", .object(options))["items"]?.arrayValue ?? []).compactMap(\.objectValue)
        _ = try? await connection.call("import.close", ["token": .string(token)])
        let rows = items.map { item in
          [
            item["name"]?.stringValue ?? "", item["folder"]?.stringValue ?? "", item["isAlreadyHere"]?.boolValue == true ? "here already" : "new",
            item["filesFound"]?.boolValue == true ? "found" : "missing",
          ]
        }
        let text = items.isEmpty ? "No transfers." : Format.table(["Name", "Folder", "In Swirl", "Files"], rows, width: width)
        show(text, json: .array(items.map(JSONValue.object)), invocation)
      } else {
        let report = try await connection.call("import.run", .object(options))
        show((reportLines(report) + restartLines(report, onServer: invocation.server == nil)).joined(separator: "\n"), json: report, invocation)
      }
    } catch {
      _ = try? await connection.call("import.close", ["token": .string(token)])
      throw error
    }
  }

  // MARK: The proxy

  /// The password of the route's proxy, which goes into the server's encrypted store and never comes back. The proxy itself
  /// stays as the settings have it.
  static func proxyPassword(clear: Bool, fromInput: Bool, _ invocation: Invocation, _ connection: any ServerConnection) async throws(Failure) {
    let settings = try await connection.call("settings.get", [:])
    guard let proxy = settings["route"]?["proxy"], proxy.objectValue != nil else {
      throw .refused("The route has no proxy. Set one up in the apps, or with swirl settings set route=…, and give its password then.")
    }
    var password = ""
    if !clear { password = try secret("Password of the proxy: ", confirm: true, fromInput: fromInput) }
    _ = try await connection.call("route.setProxy", ["proxy": proxy, "password": .string(password)])
    show(clear ? "Removed the proxy’s password." : "Saved the proxy’s password. It isn’t shown again.", json: ["saved": .bool(!clear)], invocation)
  }

  // MARK: Parts

  /// A path on the server: as it's given when it's whole, or else from this terminal's folder, which only means something on the
  /// server itself.
  static func serverPath(_ given: String, _ invocation: Invocation) throws(Failure) -> String {
    guard !given.isEmpty, !given.utf8.contains(0), given.utf8.count <= 4_096 else { throw .usage("That isn't a path.") }
    if given.hasPrefix("/") { return URL(filePath: given).standardized.path }
    guard invocation.server == nil else { throw .usage("\(given.prefix(80)) has to be a full path on the server, starting with /.") }
    let here = URL(filePath: FileManager.default.currentDirectoryPath, directoryHint: .isDirectory)
    return URL(filePath: given, relativeTo: here).absoluteURL.standardized.path
  }

  /// The person's folders first, then the server's suggestions for the others. One that keeps its place is no mapping, and on a
  /// paired server it may be outside the folders it allows, which would refuse the whole call.
  static func folders(_ given: [FolderPair], suggested: JSONValue?, _ invocation: Invocation) throws(Failure) -> JSONValue {
    var pairs: [JSONValue] = []
    for pair in given {
      let to = try serverPath(pair.to, invocation)
      pairs.append(["from": .string(pair.from), "to": .string(to)])
    }
    for item in suggested?.arrayValue ?? [] {
      guard let from = item["from"]?.stringValue, let to = item["to"]?.stringValue, from != to, !given.contains(where: { $0.from == from }) else { continue }
      pairs.append(["from": .string(from), "to": .string(to)])
    }
    return .array(pairs)
  }

  /// What a restore or an import did (the bridge's RestoreReport).
  static func reportLines(_ report: JSONValue) -> [String] {
    func count(_ key: String) -> Int { report[key]?.intValue ?? 0 }
    var lines = [
      "Transfers: \(count("added")) added, \(count("replaced")) replaced, \(count("alreadyHere")) here already, \(count("withoutFiles")) without their files, "
        + "\(count("checking")) being checked"
    ]
    let problems = (report["problems"]?.arrayValue ?? []).compactMap(\.stringValue)
    // They name transfers and folders from the other app or the backup.
    lines += problems.prefix(20).map { "  " + TerminalText.clean($0) }
    if problems.count > 20 { lines.append("  … and \(problems.count - 20) more") }
    return lines
  }

  /// A password from the terminal without showing it, twice when it's new, or one line of standard input.
  static func secret(_ prompt: String, confirm: Bool, fromInput: Bool) throws(Failure) -> String {
    if fromInput || isatty(0) != 1 {
      guard let line = readLine(strippingNewline: true), !line.isEmpty else { throw .input("No password on standard input.") }
      return line
    }
    let first = hidden(prompt)
    guard !first.isEmpty else { throw .input("No password.") }
    if confirm, hidden("The same password again: ") != first { throw .input("The two passwords aren't the same.") }
    return first
  }

  static func name(of path: String) -> String { URL(filePath: path).lastPathComponent }

  static func shown(date seconds: Double?) -> String {
    guard let seconds, seconds.isFinite else { return "–" }
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.dateFormat = "yyyy-MM-dd HH:mm"
    return formatter.string(from: Date(timeIntervalSince1970: seconds))
  }
}
