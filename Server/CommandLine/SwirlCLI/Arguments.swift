import Foundation

/// What `swirl` was asked to do: a command, and where to: Swirl Server on this computer, through its socket, or a paired
/// server, through remote control (Docs/SERVER.md, "The command line").
public struct Invocation: Sendable, Equatable {
  public var command: Command
  /// Machine-readable output: one JSON document on standard output.
  public var json = false
  /// A paired server by its name or the start of its key; nil for Swirl Server on this computer.
  public var server: String?
  /// Whose transfers, on a server with several people. Only the server's own socket can choose.
  public var user: String?
  public var socket: String?
  public var config: String?

  public init(command: Command) { self.command = command }
}

public struct Setting: Sendable, Equatable {
  public var name: String
  public var value: String

  public init(_ name: String, _ value: String) {
    self.name = name
    self.value = value
  }
}

public enum Command: Sendable, Equatable {
  case help(String?)
  case version
  case status
  case list(filter: String?, category: String?, label: String?, sort: String?)
  case add(items: [String], folder: String?, paused: Bool, category: String?, labels: [String], sequential: Bool)
  case pause([String])
  case resume([String])
  case remove([String], deleteFiles: Bool)
  case details(String)
  /// Download and upload in KiB/s, 0 for none; nil leaves one as it is.
  case speed(download: Int?, upload: Int?, alternative: Bool?)
  case categories
  case addCategory(name: String, folder: String?)
  case assignCategory(category: String, ids: [String])
  case feeds
  case addFeed(url: String, filter: String?)
  case removeFeed(String)
  case refreshFeeds(String?)
  case settings([String])
  case set([Setting])
  case devices
  case removeDevice(String)
  case deviceRights(String, String)
  case renameDevice(String, String)
  /// Opens pairing on Swirl Server on this computer, for another device.
  case openPairing(rights: String?)
  /// Pairs this computer with a server, by its QR code's link or by its code and address.
  case pair(link: String?, code: String?, address: String?)
  case servers
  case forget(String)
  /// The server's cloud connections (Connections.swift): their secrets are asked for, never given as arguments.
  case connections(ConnectionCommand)
  case hashPassword(cost: Int, fromInput: Bool)
  case completions(String)
  /// The automatic copies of the backups.
  case backups
  /// A backup in a file on the server; encrypted, it has the saved passwords too.
  case backup(file: String, encrypted: Bool, fromInput: Bool)
  case restore(RestoreRequest)
  case importFrom(ImportRequest)
  /// Sets the password of the route's proxy, read without showing it, or removes it.
  case proxyPassword(clear: Bool, fromInput: Bool)
}

public struct UsageError: Error, Sendable, Equatable, CustomStringConvertible {
  public var description: String
  public var topic: String?

  public init(_ description: String, topic: String? = nil) {
    self.description = description
    self.topic = topic
  }
}

extension Invocation {
  public static let commands = [
    "list", "add", "pause", "resume", "remove", "details", "speed", "categories", "feeds", "settings", "devices", "pair", "servers", "status",
    "connections",
    "backup", "import", "proxy-password", "hash-password", "completions", "help", "version",
  ]

  /// The apps that `swirl import` moves in from, by the names the bridge gives them.
  public static let clients = ["qbittorrent": "qBittorrent", "transmission": "transmission", "deluge": "deluge", "utorrent": "uTorrent"]

  public static func parse(_ arguments: [String]) throws(UsageError) -> Invocation {
    var words: [String] = []
    var options: [String: String] = [:]
    var flags: Set<String> = []
    var multiple: [String: [String]] = [:]
    let valued: Set<String> = [
      "server", "user", "socket", "config", "filter", "category", "label", "sort", "folder", "cost", "code", "address", "only", "map", "fallback",
      "check", "client",
    ]
    let known: Set<String> = valued.union([
      "json", "paused", "sequential", "delete-files", "help", "version", "stdin", "rights", "down", "up", "alternative", "encrypt", "replace",
      "keep-states", "dry-run", "clear",
    ])
    var index = 0
    var isOptionsEnd = false
    while index < arguments.count {
      let argument = arguments[index]
      index += 1
      if isOptionsEnd || !argument.hasPrefix("-") || argument == "-" {
        words.append(argument)
        continue
      }
      if argument == "--" {
        isOptionsEnd = true
        continue
      }
      if argument == "-h" {
        flags.insert("help")
        continue
      }
      if argument == "-j" {
        flags.insert("json")
        continue
      }
      guard argument.hasPrefix("--") else { throw UsageError("Unknown option \(argument).") }
      var name = String(argument.dropFirst(2))
      var value: String?
      if let equals = name.firstIndex(of: "=") {
        value = String(name[name.index(after: equals)...])
        name = String(name[..<equals])
      }
      guard known.contains(name) || ConnectionCommand.valued.contains(name) || ConnectionCommand.flags.contains(name) else {
        throw UsageError("Unknown option --\(name).")
      }
      if valued.contains(name) || ConnectionCommand.valued.contains(name) || ["rights", "down", "up", "alternative"].contains(name) {
        if value == nil {
          guard index < arguments.count else { throw UsageError("--\(name) needs a value.") }
          value = arguments[index]
          index += 1
        }
        if name == "label" || name == "map" { multiple[name, default: []].append(value ?? "") } else { options[name] = value }
      } else {
        guard value == nil else { throw UsageError("--\(name) takes no value.") }
        flags.insert(name)
      }
    }
    guard let first = words.first else {
      var invocation = Invocation(command: .help(nil))
      if flags.contains("version") { invocation.command = .version }
      return invocation
    }
    let rest = Array(words.dropFirst())
    var invocation = Invocation(command: .help(nil))
    invocation.json = flags.contains("json")
    invocation.server = options["server"]
    invocation.user = options["user"]
    invocation.socket = options["socket"]
    invocation.config = options["config"]
    if flags.contains("help") {
      invocation.command = .help(first)
      return invocation
    }
    invocation.command = try command(first, rest, options: options, flags: flags, labels: multiple["label"] ?? [], maps: multiple["map"] ?? [])
    return invocation
  }

  // swiftlint:disable:next cyclomatic_complexity function_body_length
  static func command(
    _ name: String, _ rest: [String], options: [String: String], flags: Set<String>, labels: [String], maps: [String] = []
  ) throws(UsageError) -> Command {
    func none() throws(UsageError) {
      guard rest.isEmpty else { throw UsageError("swirl \(name) takes no \(rest[0]).", topic: name) }
    }
    func some(_ what: String) throws(UsageError) -> [String] {
      guard !rest.isEmpty else { throw UsageError("Which \(what)? swirl \(name) <\(what)>…", topic: name) }
      return rest
    }
    /// `--map <folder there>=<folder on the server>`, as often as there are folders.
    func pairs() throws(UsageError) -> [FolderPair] {
      var result: [FolderPair] = []
      for map in maps {
        guard let equals = map.firstIndex(of: "="), equals != map.startIndex, map.index(after: equals) != map.endIndex else {
          throw UsageError("--map is <folder there>=<folder on the server>, such as --map 'D:\\Films=/srv/media/films'.", topic: name)
        }
        result.append(FolderPair(from: String(map[..<equals]), to: String(map[map.index(after: equals)...])))
      }
      return result
    }
    func isFull() throws(UsageError) -> Bool {
      guard let check = options["check"] else { return false }
      guard ["quick", "full"].contains(check) else { throw UsageError("--check is quick or full.", topic: name) }
      return check == "full"
    }
    switch name {
    case "help": return .help(rest.first)
    case "version":
      try none()
      return .version
    case "status":
      try none()
      return .status
    case "list", "ls":
      try none()
      let filters = ["all", "downloading", "seeding", "paused", "active", "error", "complete", "queued", "checking"]
      if let filter = options["filter"], !filters.contains(filter) {
        throw UsageError("--filter is one of \(filters.joined(separator: ", ")).", topic: "list")
      }
      let sorts = ["queue", "name", "added", "progress", "size", "down", "up", "ratio"]
      if let sort = options["sort"], !sorts.contains(sort) { throw UsageError("--sort is one of \(sorts.joined(separator: ", ")).", topic: "list") }
      return .list(filter: options["filter"], category: options["category"], label: labels.first, sort: options["sort"])
    case "add":
      return .add(
        items: try some("file, magnet link or web address"), folder: options["folder"], paused: flags.contains("paused"), category: options["category"],
        labels: labels, sequential: flags.contains("sequential"))
    case "pause": return .pause(try some("transfer"))
    case "resume": return .resume(try some("transfer"))
    case "remove", "rm": return .remove(try some("transfer"), deleteFiles: flags.contains("delete-files"))
    case "details", "show":
      guard rest.count == 1 else { throw UsageError("Which transfer? swirl details <transfer>", topic: "details") }
      return .details(rest[0])
    case "speed":
      try none()
      func limit(_ key: String) throws(UsageError) -> Int? {
        guard let text = options[key] else { return nil }
        if ["off", "none", "unlimited", "0"].contains(text.lowercased()) { return 0 }
        guard let number = Int(text), number > 0, number <= 10_000_000 else {
          throw UsageError("--\(key) is KiB/s, such as 5000, or off.", topic: "speed")
        }
        return number
      }
      var alternative: Bool?
      if let text = options["alternative"] {
        switch text.lowercased() {
        case "on", "yes", "true": alternative = true
        case "off", "no", "false": alternative = false
        default: throw UsageError("--alternative is on or off.", topic: "speed")
        }
      }
      return .speed(download: try limit("down"), upload: try limit("up"), alternative: alternative)
    case "categories", "category":
      guard let action = rest.first else { return .categories }
      switch action {
      case "add":
        guard rest.count == 2 else { throw UsageError("swirl categories add <name> [--folder <folder>]", topic: "categories") }
        return .addCategory(name: rest[1], folder: options["folder"])
      case "assign":
        guard rest.count >= 3 else { throw UsageError("swirl categories assign <category> <transfer>…", topic: "categories") }
        return .assignCategory(category: rest[1], ids: Array(rest.dropFirst(2)))
      case "list":
        return .categories
      default: throw UsageError("swirl categories [list | add <name> | assign <category> <transfer>…]", topic: "categories")
      }
    case "feeds", "feed":
      guard let action = rest.first else { return .feeds }
      switch action {
      case "list": return .feeds
      case "add":
        guard rest.count == 2 else { throw UsageError("swirl feeds add <address> [--filter <words>]", topic: "feeds") }
        return .addFeed(url: rest[1], filter: options["filter"])
      case "remove":
        guard rest.count == 2 else { throw UsageError("swirl feeds remove <feed>", topic: "feeds") }
        return .removeFeed(rest[1])
      case "refresh":
        guard rest.count <= 2 else { throw UsageError("swirl feeds refresh [<feed>]", topic: "feeds") }
        return .refreshFeeds(rest.count == 2 ? rest[1] : nil)
      default: throw UsageError("swirl feeds [list | add <address> | remove <feed> | refresh [<feed>]]", topic: "feeds")
      }
    case "settings", "setting":
      guard let action = rest.first else { return .settings([]) }
      switch action {
      case "get": return .settings(Array(rest.dropFirst()))
      case "set":
        let pairs = Array(rest.dropFirst())
        guard !pairs.isEmpty else { throw UsageError("swirl settings set <name>=<value>…", topic: "settings") }
        var settings: [Setting] = []
        for pair in pairs {
          guard let equals = pair.firstIndex(of: "="), equals != pair.startIndex else {
            throw UsageError("\(pair.prefix(60)) isn't <name>=<value>.", topic: "settings")
          }
          settings.append(Setting(String(pair[..<equals]), String(pair[pair.index(after: equals)...])))
        }
        return .set(settings)
      default: return .settings(rest)
      }
    case "devices", "device":
      guard let action = rest.first else { return .devices }
      switch action {
      case "list": return .devices
      case "remove":
        guard rest.count == 2 else { throw UsageError("swirl devices remove <device>", topic: "devices") }
        return .removeDevice(rest[1])
      case "rights":
        guard rest.count == 3, ["look", "add", "control", "manage"].contains(rest[2]) else {
          throw UsageError("swirl devices rights <device> look|add|control|manage", topic: "devices")
        }
        return .deviceRights(rest[1], rest[2])
      case "rename":
        guard rest.count == 3 else { throw UsageError("swirl devices rename <device> <name>", topic: "devices") }
        return .renameDevice(rest[1], rest[2])
      default: throw UsageError("swirl devices [list | remove <device> | rights <device> <rights> | rename <device> <name>]", topic: "devices")
      }
    case "pair":
      if let rights = options["rights"], !["look", "add", "control", "manage"].contains(rights) {
        throw UsageError("--rights is one of look, add, control and manage.", topic: "pair")
      }
      if let code = options["code"] {
        guard rest.isEmpty, let address = options["address"] else { throw UsageError("swirl pair --code <code> --address <host:port>", topic: "pair") }
        return .pair(link: nil, code: code, address: address)
      }
      if let link = rest.first {
        guard rest.count == 1, link.lowercased().hasPrefix("swirl://") else { throw UsageError("swirl pair <swirl://pair… link>", topic: "pair") }
        return .pair(link: link, code: nil, address: nil)
      }
      return .openPairing(rights: options["rights"])
    case "servers":
      guard let action = rest.first else { return .servers }
      guard action == "forget", rest.count == 2 else { throw UsageError("swirl servers [forget <server>]", topic: "servers") }
      return .forget(rest[1])
    case "connections", "connection":
      return .connections(try ConnectionCommand.parse(rest, options: options, flags: flags))
    case "hash-password":
      try none()
      var cost = 17
      if let text = options["cost"] {
        guard let number = Int(text), (14...18).contains(number) else { throw UsageError("--cost is from 14 to 18 (2^cost).", topic: "hash-password") }
        cost = number
      }
      return .hashPassword(cost: cost, fromInput: flags.contains("stdin"))
    case "backup", "backups":
      switch rest.first ?? "list" {
      case "list":
        guard rest.count <= 1 else { throw UsageError("swirl backup list takes no \(rest[1].prefix(40)).", topic: "backup") }
        return .backups
      case "create":
        guard rest.count == 2 else { throw UsageError("swirl backup create <file> [--encrypt] [--stdin]", topic: "backup") }
        return .backup(file: rest[1], encrypted: flags.contains("encrypt") || flags.contains("stdin"), fromInput: flags.contains("stdin"))
      case "restore":
        guard rest.count == 2 else { throw UsageError("swirl backup restore <file|copy|latest> [--only …] [--map <from>=<to>]…", topic: "backup") }
        var parts = RestoreRequest.allParts
        if let only = options["only"] {
          parts = Set(only.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces).lowercased() })
          guard !parts.isEmpty, parts.isSubset(of: RestoreRequest.allParts) else {
            throw UsageError("--only is one or more of transfers, settings, feeds and connections, such as --only transfers,feeds.", topic: "backup")
          }
        }
        return .restore(
          RestoreRequest(
            file: rest[1], parts: parts, folders: try pairs(), fallback: options["fallback"], replaces: flags.contains("replace"), fullCheck: try isFull(),
            fromInput: flags.contains("stdin")))
      default: throw UsageError("swirl backup [list | create <file> | restore <file|copy|latest>]", topic: "backup")
      }
    case "import":
      guard rest.count == 1 else { throw UsageError("swirl import <folder> [--client <app>] [--map <from>=<to>]… [--dry-run]", topic: "import") }
      var client: String?
      if let given = options["client"] {
        guard let app = Invocation.clients[given.lowercased()] else {
          throw UsageError("--client is one of qbittorrent, transmission, deluge and utorrent.", topic: "import")
        }
        client = app
      }
      return .importFrom(
        ImportRequest(
          folder: rest[0], client: client, folders: try pairs(), fallback: options["fallback"], keepsStates: flags.contains("keep-states"),
          fullCheck: try isFull(), dryRun: flags.contains("dry-run")))
    case "proxy-password":
      try none()
      guard !(flags.contains("clear") && flags.contains("stdin")) else { throw UsageError("--clear takes no password.", topic: "proxy-password") }
      return .proxyPassword(clear: flags.contains("clear"), fromInput: flags.contains("stdin"))
    case "completions":
      guard rest.count == 1, ["bash", "zsh", "fish"].contains(rest[0]) else { throw UsageError("swirl completions bash|zsh|fish", topic: "completions") }
      return .completions(rest[0])
    default:
      throw UsageError("Unknown command \(name.prefix(40)).")
    }
  }
}

/// The words of `swirl --help` and `swirl help <command>`.
public enum Help {
  public static let overview = """
    Usage: swirl <command> [options]

    Transfers
      list                      Lists the transfers (--filter, --category, --label, --sort)
      add <file|magnet|link>…   Adds torrent files, magnet links or web addresses (--folder, --paused, --category, --label, --sequential)
      pause <transfer>…         Pauses transfers; a transfer is the start of its hash, its name, or all
      resume <transfer>…        Resumes them
      remove <transfer>…        Removes them from the list (--delete-files deletes what they downloaded too)
      details <transfer>        Shows one transfer with its files and trackers
      speed                     Shows the speed limits, or changes them (--down, --up in KiB/s or off, --alternative on|off)
      categories                Lists the categories; categories add <name>, categories assign <category> <transfer>…
      feeds                     Lists the feeds; feeds add <address>, feeds remove <feed>, feeds refresh [<feed>]

    The server
      status                    Says how the server is
      settings [get] [<name>…]  Shows settings; settings set <name>=<value>… changes them
      connections               Lists the cloud connections; connections add <service>, change|test|remove <connection>
      devices                   Lists the paired devices; devices remove|rights|rename <device> …
      pair                      Pairs a device with Swirl Server on this computer (--rights, --user)
      pair <link>               Pairs this computer with a server, by its QR code's link
      pair --code <code> --address <host:port>
                                The same, by the eight digits that the server shows
      servers                   Lists the servers this computer is paired with; servers forget <server>
      hash-password             Makes the hash of a password for [compatibility.*] password-hash (--cost, --stdin)
      completions bash|zsh|fish Prints the completions for a shell

    Backups and moving in
      backup                    Lists the automatic copies; backup create <file>, backup restore <file|copy|latest>
      import <folder>           Moves in the transfers of qBittorrent, Transmission, Deluge or µTorrent from their folder
      proxy-password            Sets the password of the route's proxy, read without showing it (--clear, --stdin)

    Options
      --server <server>   A paired server, by its name or the start of its key. Without it, Swirl Server on this computer
      --user <name>       Whose transfers, on a server with several people (on this computer only)
      --json, -j          Machine-readable output
      --socket <path>     The server's socket, otherwise from its settings file (--config, SWIRL_CONFIG)
      --help, -h          Help for a command

    Exit codes: 0 done, 1 refused or not found, 64 a wrong command, 65 input that can't be used, 69 the server can't be
    reached, 75 the server is busy, 77 not allowed.
    """

  public static func text(for topic: String?) -> String {
    switch topic {
    case "list", "ls":
      return """
        Usage: swirl list [--filter <filter>] [--category <name>] [--label <label>] [--sort <order>] [--json]

        Filters: all, downloading, seeding, paused, active, error, complete, queued, checking.
        Orders: queue (the usual), name, added, progress, size, down, up, ratio.
        """
    case "add":
      return """
        Usage: swirl add <file|magnet|link>… [--folder <folder>] [--paused] [--category <name>] [--label <label>]… [--sequential]

        A file is read here and sent to the server. A magnet link is added as it is. A web address is opened by the server, along
        its own route, the way a link pasted into the apps is: a torrent, a video, or an ordinary download. A paired server
        (--server) downloads it as an ordinary file, since it opens links only for its own screens.
        The folder has to be one the server allows, such as inside its downloads.
        """
    case "pause", "resume", "remove", "rm", "details", "show":
      return """
        Usage: swirl pause|resume|remove <transfer>… ; swirl details <transfer>

        A transfer is the start of its hash (at least six characters, as `swirl list` shows), its whole name, or all.
        remove --delete-files also deletes what it downloaded.
        """
    case "speed":
      return """
        Usage: swirl speed [--down <KiB/s|off>] [--up <KiB/s|off>] [--alternative on|off]

        Without options, it shows the limits for everything.
        """
    case "categories", "category":
      return """
        Usage: swirl categories [list]
               swirl categories add <name> [--folder <folder>]
               swirl categories assign <category> <transfer>…    (the category's name, or "" for none)
        """
    case "feeds", "feed":
      return """
        Usage: swirl feeds [list]
               swirl feeds add <address> [--filter <words>]
               swirl feeds remove <feed>           (the start of its id, or its title)
               swirl feeds refresh [<feed>]
        """
    case "settings", "setting":
      return """
        Usage: swirl settings [get] [<name>…]
               swirl settings set <name>=<value>…

        Names are those of the apps' settings (Docs/MOBILE.md, settings.set), such as downloadLimit or maxConnections. A value
        is true, false, a number, JSON, or else text. Settings in the server's file win again when the file changes them.
        """
    case "devices", "device", "pair", "servers":
      return """
        Usage: swirl devices [list]
               swirl devices remove <device>
               swirl devices rights <device> look|add|control|manage
               swirl devices rename <device> <name>
               swirl pair [--rights <rights>] [--user <name>]
               swirl pair <swirl://pair… link>
               swirl pair --code <code> --address <host:port>
               swirl servers [forget <server>]

        On the server itself, devices and pair need the server's own user or root, as swirl-server pair does. A device is the
        start of its id. With --server, devices lists the devices of a paired server, which needs the right to manage it.
        pair with a link or a code pairs this computer with a server, which --server then names.
        """
    case "connections", "connection":
      return ConnectionCommand.help
    case "hash-password":
      return """
        Usage: swirl hash-password [--cost <14…18>] [--stdin]

        Asks for a password twice and prints its hash, for password-hash in [compatibility.transmission] or
        [compatibility.qbittorrent]. --stdin reads one line instead. The cost is 17 unless it's given: 128 MB and about a
        second for each sign-in that's checked.
        """
    case "completions":
      return """
        Usage: swirl completions bash|zsh|fish

          bash: swirl completions bash > /etc/bash_completion.d/swirl
          zsh:  swirl completions zsh > "${fpath[1]}/_swirl"
          fish: swirl completions fish > ~/.config/fish/completions/swirl.fish
        """
    case "status":
      return "Usage: swirl status [--json]\n\nThe server's name and version, whether every person's engine runs, the speeds and the transfers."
    case "backup", "backups":
      return """
        Usage: swirl backup [list]
               swirl backup create <file> [--encrypt] [--stdin]
               swirl backup restore <file|copy|latest> [--only transfers,settings,feeds,connections] [--map <from>=<to>]…
                                    [--fallback <folder>] [--replace] [--check quick|full] [--stdin]

        Files are on the server. create writes everything into one file; --encrypt asks twice for a password (--stdin reads
        one line) and then keeps the saved passwords in it too. From another computer (--server) a backup is always encrypted,
        and its file has to be in a folder the server allows. restore opens a file, an automatic copy by its name, or the
        newest one (latest), and asks for its password when it has one. --map says where a folder of the backup is on the
        server and --fallback where whatever has no place goes; the server suggests the others. The server then starts its
        engine again, which puts the settings and feeds in place; while it makes a backup or a torrent, they come back at its
        next start. From another computer, nothing comes back outside the folders the server allows.
        """
    case "import":
      return """
        Usage: swirl import <folder> [--client qbittorrent|transmission|deluge|utorrent] [--map <from>=<to>]… [--fallback <folder>]
                            [--keep-states] [--check quick|full] [--dry-run]

        Moves in another app's transfers from its folder on the server, such as qBittorrent's BT_backup or Transmission's
        configuration folder; the app is found by itself unless --client names it. Without --keep-states everything comes in
        paused, so that two apps never write the same files. Their categories become labels. --dry-run only shows what would
        come in, and where.
        """
    case "proxy-password":
      return """
        Usage: swirl proxy-password [--clear] [--stdin]

        Asks twice for the password of the proxy in the route's settings, without showing it, and keeps it in the server's
        encrypted store; --stdin reads one line instead, and --clear removes it. It's never an argument that ps would show,
        and it never comes back.
        """
    default:
      return overview
    }
  }
}
