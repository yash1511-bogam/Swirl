import Foundation
import Testing

/// What Swirl writes to the system's log, and what a crash report says, may not tell who someone is or what they download:
/// no names, addresses, links or passwords. This reads the sources of everything that ships and fails when a log line could carry
/// such a value. Every value in a log message says what it may show: `privacy: .private`, `.private(mask: .hash)` where lines about
/// the same thing have to be told apart, or `.public` for what can't name anyone, which is reviewed here, in `reviewed`. An error is
/// logged by its `kindForLog`, which may be public, and its description stays private.
@Suite("Quiet logs", .timeLimit(.minutes(5)))
struct QuietLogsTests {
  /// Values that are public in the log, and other places that write to it or into crash reports, each with why that's safe. Whoever
  /// adds one says why here, and whoever removes one takes its line out.
  static let reviewed: [String: [String: String]] = [
    "App/Integration/System/WhenDone.swift": ["self.action.rawValue": "Sleep, shut down or quit."],
    "App/Integration/System/SleepPrevention.swift": [
      "details": "Fixed English words for the kinds of work, from details(for:).", "result": "An IOReturn code.",
    ],
    "iOS/App/Integration/LiveActivityController.swift": [
      "new.id": "The random identifier ActivityKit gives a Live Activity.",
      "String(describing: new.activityState)": "Whether the Live Activity is active, ended or dismissed.",
    ],
    "iOS/App/Integration/BackgroundUploads.swift": [
      "taken.count": "A count.", "reason": "One of two fixed phrases: why parts go Swirl's own way (takeBack(because:)).",
    ],
    "iOS/App/Integration/BackgroundDownloads.swift": ["tasks.count": "A count.", "keys.count": "A count."],
    "Packages/TorrentKit/Sources/TorrentEngine/Session/TorrentSession+Reachability.swift": [
      "found": "Which kinds of address and transport the check reached, in words such as \"ipv4 tcp reached\".",
    ],
    "Packages/TorrentKit/Sources/NetworkRoute/Relay.swift": ["found": "The relay's port on 127.0.0.1."],
    "Packages/TorrentKit/Sources/NetworkRoute/Router.swift": [
      "outcome.handlers.count": "A count.", "kinds": "Names of kinds of traffic, such as \"dht peers\".",
    ],
    "Packages/TorrentKit/Sources/TorrentEngine/Network/AddressFilter.swift": [
      "ban.reason.rawValue": "Why a peer was banned, one of a few words.", "ban.strikes": "A count.", "entries": "A count.",
      #"isNew ? "new" : "unchanged""#: "One of two words.", "combined?.ipv4Count ?? 0": "A count.", "combined?.ipv6Count ?? 0": "A count.",
    ],
    "Packages/TorrentKit/Sources/TorrentEngine/PortMapping/PortMapper.swift": ["Int(port)": "A port of this device, which peers see anyway."],
    "Packages/TorrentKit/Sources/TorrentEngine/Session/TorrentSession+Network.swift": ["port": "The listening port, which every peer and tracker sees."],
    "Packages/TorrentKit/Sources/TorrentEngine/Streaming/StreamServer.swift": [
      "self.port ?? 0": "The player's server on 127.0.0.1. Its addresses have a random part, which is never logged.",
    ],
    "Packages/TorrentKit/Sources/TorrentEngine/Engine.swift": [
      "print(": "Trace.log, only when whoever starts the engine sets SWIRL_TRACE. It writes to standard output, never to the system's log.",
    ],
    "Packages/TorrentKit/Sources/TorrentCore/MagnetLink.swift": [
      #"try! MagnetLink("magnet:?xt=urn:btih:\(String(repeating: "0", count: 40))")"#: "A fixed link, which can't fail.",
    ],
    "Packages/TorrentKit/Android/OSLog/Logger.swift": [
      "__android_log_write(": "The stand-in for Apple's Logger: debug builds only, with LogMessage's rules for what's shown.",
    ],
    "Android/app/src/main/kotlin/app/bitrig/swirl/Demo.kt": ["*": "Debug builds only: every way in is behind BuildConfig.DEBUG, for tests and pictures."],
    "Android/app/src/main/kotlin/app/bitrig/swirl/system/Trace.kt": ["Log.d(tag, words())": "trace { }, which only debug builds have."],
    "Android/Bridge/kotlin/app/swirl/bridge/ScriptRunner.kt": [
      #"Log.w("Swirl", "A script failed: ${e.javaClass.name}")"#: "Only the class of the error, never what it says.",
    ],
    "Android/Bridge/kotlin/app/swirl/bridge/ToolSandbox.kt": [
      #"Log.w("Swirl", "A sandboxed tool failed: ${e.javaClass.name}")"#: "Only the class of the error, never what it says.",
    ],
    "Android/Bridge/kotlin/app/swirl/bridge/SwirlNative.kt": [
      #"Log.e("Swirl", "Couldn't load the engine", it)"#: "The error names a library or a symbol of the app, nothing of the person's.",
    ],
    "Packages/TorrentKit/Sources/CloudStorage/Crypt/CryptDrive.swift": ["left": "A count."],
    // Swirl Server names a person by their place in the settings file (ServerSettings.User.number), never by their name.
    "Server/Sources/SwirlServer/Commands.swift": [
      "print(": "`swirl-server version` writes its version number to standard output, for whoever asked.", "Version.number": "Swirl Server's version.",
      "number": "A person's place in the settings file.", "settings.users.count - failures.count": "A count.",
      "isolation": "Which of the kernel's limits FFmpeg and QuickJS get, in fixed words of Swirl's guard (ToolIsolation.report).",
    ],
    "Server/Sources/SwirlServer/Compatibility+Server.swift": [
      "interface.kind.rawValue": "transmission or qbittorrent.", "person.number": "A person's place in the settings file.",
      "String(describing: type(of: error))": "Only the type of the error, never what it says.",
    ],
    "Server/Sources/SwirlServer/EngineChild+Watches.swift": [
      "level.rawValue": "normal, warning or critical.", "torrents.count + web.count + media.count": "A count.",
    ],
    "Server/Sources/SwirlServer/EngineChild.swift": [
      "start.user": "A person's place in the settings file.", "user": "A person's place in the settings file.", "changed.count": "A count.",
    ],
    "Server/Sources/SwirlServer/PersonEngine.swift": ["self.number": "A person's place in the settings file."],
    "Server/Sources/SwirlServer/RemoteControl.swift": [
      "number": "A person's place in the settings file.", "port": "Remote control's port, which the server announces to every device anyway.",
      "self.people.count": "A count.", "reachText": "One of three fixed phrases for where devices may connect from.",
    ],
    "Server/Sources/SwirlServer/Rollback.swift": [
      "previous": "The version that last opened the library, as Swirl Server wrote it: letters, digits and .-+_ only (Rollback.folder).",
    ],
    "Server/Sources/SwirlServer/Supervisor.swift": [
      "number": "A person's place in the settings file.", "engine.number": "A person's place in the settings file.", "code": "An exit code.",
      "wait.components.seconds": "Seconds until the next start.",
    ],
    "Server/Sources/SwirlServer/WebPage.swift": [
      "number": "A person's place in the settings file.", "setup.person": "A person's place in the settings file.",
      "self.ports.first ?? web.port": "The web page's port, which every browser that opens it sees.",
      "certificate": "One of two fixed phrases for which certificate the page has.",
      #"passkey == nil ? "a password and a code" : "a passkey""#: "One of two fixed phrases.",
    ],
    "Server/CommandLine/SwirlCLI/Run.swift": [
      "print(": "The command line `swirl` answers on its standard output, for whoever runs it. That's no log.",
    ],
  ]

  /// Folders with what ships. Tests and what's only built for them are left out.
  static let folders = [
    "App", "iOS", "Shared", "Widget Extension", "Share Extension", "Safari Extension", "Media Service", "Packages/TorrentKit/Sources",
    "Packages/TorrentKit/Android", "Android/Bridge/Sources", "Android/Bridge/kotlin", "Android/app/src/main", "Scripts/media-tools", "Scripts/mobile-tools",
    "Server/Sources", "Server/CommandLine", "Server/Compatibility", "Packages/TorrentKit/Linux",
  ]

  /// What's found in one file: values that are public in log messages, other writers and crash messages, by a key that `reviewed`
  /// uses, and values that don't say what they may show.
  struct Findings: Equatable {
    var reviewable: Set<String> = []
    var unmarked: Set<String> = []
  }

  // MARK: Reading sources

  /// Reads code, string literals and comments, and keeps what's interpolated into each string.
  struct Reader {
    let characters: [Character]
    var index: Int
    let isKotlin: Bool
    var interpolations: [String] = []

    init(_ characters: [Character], at index: Int, isKotlin: Bool = false) {
      self.characters = characters
      self.index = index
      self.isKotlin = isKotlin
    }

    func peek(_ offset: Int = 0) -> Character? { index + offset < characters.count ? characters[index + offset] : nil }

    /// Reads up to the `)` that closes an opening one just before `index`, and stands after it. False if the file ends first.
    mutating func closeParenthesis() -> Bool {
      var depth = 0
      while let character = peek() {
        if skipComment() { continue }
        if character == "\"" {
          guard string() else { return false }
          continue
        }
        index += 1
        if character == "(" || character == "[" || character == "{" {
          depth += 1
        } else if character == ")" || character == "]" || character == "}" {
          if depth == 0 { return character == ")" }
          depth -= 1
        }
      }
      return false
    }

    /// Passes a comment that starts here, if one does.
    mutating func skipComment() -> Bool {
      guard peek() == "/" else { return false }
      if peek(1) == "/" {
        while let character = peek(), character != "\n" { index += 1 }
        return true
      }
      if peek(1) == "*" {
        index += 2
        while peek() != nil, !(peek() == "*" && peek(1) == "/") { index += 1 }
        index = min(index + 2, characters.count)
        return true
      }
      return false
    }

    /// Reads a string literal that starts here, and notes its interpolations: `\(…)` in Swift, `${…}` and `$name` in Kotlin.
    mutating func string() -> Bool {
      let isLong = peek(1) == "\"" && peek(2) == "\""
      index += isLong ? 3 : 1
      while let character = peek() {
        if character == "\\" {
          if !isKotlin, peek(1) == "(" {
            index += 2
            let start = index
            guard closeParenthesis() else { return false }
            interpolations.append(String(characters[start..<(index - 1)]))
          } else {
            index += 2
          }
          continue
        }
        if isKotlin, character == "$", let next = peek(1), next == "{" || next.isLetter || next == "_" {
          interpolations.append("$")
        }
        if character == "\"" {
          if !isLong {
            index += 1
            return true
          }
          if peek(1) == "\"", peek(2) == "\"" {
            index += 3
            return true
          }
        }
        if character == "\n", !isLong { return false }
        index += 1
      }
      return false
    }
  }

  /// The file without comments and string literals' contents, so that what's looked for isn't found in them. Each is replaced by
  /// spaces of the same length, and line breaks stay.
  static func code(_ characters: [Character], isKotlin: Bool) -> [Character] {
    var reader = Reader(characters, at: 0, isKotlin: isKotlin)
    var result = characters
    func blank(_ range: Range<Int>) { for index in range where result[index] != "\n" { result[index] = " " } }
    while let character = reader.peek() {
      let start = reader.index
      if reader.skipComment() {
        blank(start..<reader.index)
      } else if character == "\"" {
        if !reader.string() { reader.index = min(start + 1, characters.count) }
        if reader.index - start > 2 { blank((start + 1)..<(reader.index - 1)) }
      } else {
        reader.index += 1
      }
    }
    return result
  }

  /// A file, and the same without comments and strings, with where each of its characters starts in UTF-16, as regular
  /// expressions count.
  struct Source {
    let characters: [Character]
    let code: [Character]
    let text: String
    /// For an offset in UTF-16 where a character starts, which character that is.
    let starts: [Int]

    init(_ text: String, isKotlin: Bool) {
      characters = Array(text)
      code = QuietLogsTests.code(characters, isKotlin: isKotlin)
      self.text = String(code)
      var starts = Array(repeating: -1, count: self.text.utf16.count + 1)
      var offset = 0
      for (index, character) in code.enumerated() {
        starts[offset] = index
        offset += character.utf16.count
      }
      starts[offset] = code.count
      self.starts = starts
    }

    /// Where each match of the pattern ends in the code, in characters.
    func ends(of pattern: String) -> [Int] {
      guard let expression = try? NSRegularExpression(pattern: pattern) else { return [] }
      return expression.matches(in: text, range: NSRange(location: 0, length: starts.count - 1)).compactMap { match in
        let end = match.range.location + match.range.length
        return end < starts.count && starts[end] >= 0 ? starts[end] : nil
      }
    }
  }

  static func collapsed(_ text: String) -> String {
    text.split(whereSeparator: { $0 == " " || $0 == "\n" || $0 == "\t" }).joined(separator: " ")
  }

  /// The first argument of an interpolation, and what its `privacy:` says, or nil without one.
  static func split(_ interpolation: String) -> (value: String, privacy: String?) {
    var reader = Reader(Array(interpolation), at: 0)
    var depth = 0, end = interpolation.count
    while let character = reader.peek() {
      if character == "\"" {
        if !reader.string() { break }
        continue
      }
      if character == "(" || character == "[" { depth += 1 } else if character == ")" || character == "]" { depth -= 1 }
      if character == ",", depth == 0 {
        end = reader.index
        break
      }
      reader.index += 1
    }
    let value = collapsed(String(Array(interpolation)[..<end]))
    let rest = String(Array(interpolation)[end...])
    let privacy = rest.firstMatch(of: /privacy:\s*\.(\w+)(\(mask:\s*\.\w+\))?/).map { String($0.1) + ($0.2.map { _ in "+mask" } ?? "") }
    return (value, privacy)
  }

  // MARK: What's looked for

  static let levels = "(?:trace|debug|info|notice|warning|error|critical|fault|log)"
  static let swiftWriters = ["print", "debugPrint", "dump", "NSLog", "os_log", "__android_log_write", "__android_log_print", "__android_log_buf_write"]
  static let crashes = ["fatalError", "preconditionFailure", "precondition", "assertionFailure", "assert"]
  static let cWriters = ["__android_log_write", "__android_log_print", "__android_log_vprint", "__android_log_buf_write", "syslog", "os_log", "NSLog"]
  static let kotlinWriters = ["printStackTrace", "System.out.print", "System.err.print", "println"]

  static func findings(in text: String, kind: String) -> Findings {
    let isKotlin = kind == "kt" || kind == "java"
    let source = Source(text, isKotlin: isKotlin)
    let characters = source.characters
    var found = Findings()
    switch kind {
    case "swift":
      // Whatever a Logger is kept in.
      var names: Set<String> = ["logger"]
      for match in source.text.matches(of: /(\w+)\s*(?::\s*Logger\s*)?=\s*Logger\(/) { names.insert(String(match.1)) }
      // And a Logger made just for one line, as in `Logger(subsystem: "Swirl", category: "Web").error(…)`.
      let receivers = (names.sorted().map(NSRegularExpression.escapedPattern(for:)) + [#"Logger\([^()]*\)"#]).joined(separator: "|")
      for end in source.ends(of: "(?<![A-Za-z0-9_])(?:\(receivers))\\.\(levels)\\(") {
        var reader = Reader(characters, at: end)
        guard reader.closeParenthesis() else { continue }
        for interpolation in reader.interpolations {
          let (value, privacy) = split(interpolation)
          switch privacy ?? "" {
          case "private", "private+mask", "sensitive", "sensitive+mask": break
          case "public" where value.hasSuffix(".kindForLog"): break
          case "public": found.reviewable.insert(value)
          default: found.unmarked.insert(value)
          }
        }
      }
      for writer in swiftWriters where !source.ends(of: "(?<![A-Za-z0-9_.])\(writer)\\(").isEmpty { found.reviewable.insert(writer + "(") }
      for crash in crashes {
        for end in source.ends(of: "(?<![A-Za-z0-9_.])\(crash)\\(") {
          var reader = Reader(characters, at: end)
          guard reader.closeParenthesis() else { continue }
          for interpolation in reader.interpolations { found.reviewable.insert("\(crash): \(split(interpolation).value)") }
        }
      }
      for end in source.ends(of: "(?<![A-Za-z0-9_])try!") {
        let line = characters[(end - 4)...].prefix { $0 != "\n" }
        found.reviewable.insert(collapsed(String(line)))
      }
    case "kt", "java":
      for end in source.ends(of: "(?<![A-Za-z0-9_])Log\\.(?:v|d|i|w|e|wtf)\\(") {
        var start = end - 1
        while start > 0, !" ({\n".contains(characters[start - 1]) { start -= 1 }
        var reader = Reader(characters, at: end, isKotlin: true)
        guard reader.closeParenthesis() else { continue }
        let call = String(characters[start..<reader.index])
        let arguments = String(characters[end..<(reader.index - 1)])
        if !isQuiet(arguments) { found.reviewable.insert(collapsed(call)) }
      }
      for writer in kotlinWriters where !source.ends(of: "(?<![A-Za-z0-9_])\(NSRegularExpression.escapedPattern(for: writer))\\(").isEmpty {
        found.reviewable.insert(writer + "(")
      }
    case "c", "h", "m":
      for writer in cWriters where !source.ends(of: "(?<![A-Za-z0-9_])\(writer)\\(").isEmpty { found.reviewable.insert(writer + "(") }
    default: break
    }
    return found
  }

  /// A Kotlin call to Android's log says nothing of anyone if it's a tag and one plain text, without values and without an error.
  static func isQuiet(_ arguments: String) -> Bool {
    var reader = Reader(Array(arguments), at: 0, isKotlin: true)
    var parts: [String] = [], start = 0, depth = 0
    while let character = reader.peek() {
      if character == "\"" {
        guard reader.string() else { return false }
        continue
      }
      if "([{".contains(character) { depth += 1 } else if ")]}".contains(character) { depth -= 1 }
      if character == ",", depth == 0 {
        parts.append(String(Array(arguments)[start..<reader.index]))
        start = reader.index + 1
      }
      reader.index += 1
    }
    parts.append(String(Array(arguments)[start...]))
    guard parts.count == 2 else { return false }
    let message = parts[1].trimmingCharacters(in: .whitespacesAndNewlines)
    var literal = Reader(Array(message), at: 0, isKotlin: true)
    return message.hasPrefix("\"") && literal.string() && literal.index == message.count && literal.interpolations.isEmpty
  }

  /// The repository, from where this file is. Nil where the sources aren't there, such as on a phone.
  static let root: URL? = {
    var root = URL(filePath: #filePath)
    for _ in 0..<5 { root.deleteLastPathComponent() }
    return FileManager.default.fileExists(atPath: root.appending(path: "Docs/ARCHITECTURE.md").path) ? root : nil
  }()

  static func scan(_ root: URL) -> [String: Findings] {
    var all: [String: Findings] = [:]
    for folder in folders {
      let keys: [URLResourceKey] = [.isSymbolicLinkKey]
      guard let files = FileManager.default.enumerator(at: root.appending(path: folder), includingPropertiesForKeys: keys) else { continue }
      for case let file as URL in files {
        // The Android bridge links to the shared model's files, which are read where they are.
        if (try? file.resourceValues(forKeys: Set(keys)))?.isSymbolicLink == true { continue }
        let path = String(file.path.dropFirst(root.path.count + 1))
        let kind = (path as NSString).pathExtension
        guard ["swift", "kt", "java", "c", "h", "m"].contains(kind),
          !path.split(separator: "/").contains(where: { ["Tests", "UITests", "test", "build", ".build"].contains($0) }),
          let text = try? String(contentsOf: file, encoding: .utf8)
        else { continue }
        let found = findings(in: text, kind: kind)
        if found != Findings() { all[path] = found }
      }
    }
    return all
  }

  @Test(.enabled(if: QuietLogsTests.root != nil)) func logsSayNothingOfAnyone() throws {
    let found = Self.scan(try #require(Self.root))
    let unmarked = found.filter { !$0.value.unmarked.isEmpty }.map { "\($0.key): \($0.value.unmarked.sorted())" }.sorted()
    #expect(
      unmarked.isEmpty,
      "Say what these may show in the log: privacy: .private, .private(mask: .hash) to tell lines apart, or .public with a reason in `reviewed`: \(unmarked)")
    var unknown: [String] = []
    for (path, findings) in found {
      let allowed = Self.reviewed[path] ?? [:]
      if allowed["*"] != nil { continue }
      unknown += findings.reviewable.filter { allowed[$0] == nil }.map { "\(path): \($0)" }
    }
    #expect(unknown.sorted().isEmpty, "These could put a name, an address, a link or a password into the log or a crash report. Make them private, or say why not in `reviewed`: \(unknown.sorted())")
    var stale: [String] = []
    for (path, allowed) in Self.reviewed {
      let reviewable = found[path]?.reviewable ?? []
      stale += allowed.keys.filter { $0 == "*" ? reviewable.isEmpty : !reviewable.contains($0) }.map { "\(path): \($0)" }
    }
    #expect(stale.sorted().isEmpty, "These aren't there anymore: take them out of `reviewed`: \(stale.sorted())")
  }

  @Test func findsWhatSwiftLogs() {
    func found(_ text: String) -> Findings { Self.findings(in: text, kind: "swift") }
    #expect(found(#"logger.info("Added \(name)")"#).unmarked == ["name"])
    #expect(found(#"Self.logger.notice("Added \(name, privacy: .public) on \(port, privacy: .public)")"#).reviewable == ["name", "port"])
    #expect(found(#"logger.error("\(id.rawValue, privacy: .private(mask: .hash)): \(message, privacy: .private)")"#) == Findings())
    #expect(found(#"logger.error("Failed: \(error.kindForLog, privacy: .public) \(String(describing: error), privacy: .private)")"#) == Findings())
    #expect(found(#"logger.error("Failed: \(error.localizedDescription, privacy: .public)")"#).reviewable == ["error.localizedDescription"])
    #expect(found("logger.notice(\n  \"Closed (some) \\(isNew ? \"a)\" : \"b\", privacy: .public) of \\(count)\")").reviewable == [#"isNew ? "a)" : "b""#])
    #expect(found("logger.notice(\n  \"Closed (some) \\(isNew ? \"a)\" : \"b\", privacy: .public) of \\(count)\")").unmarked == ["count"])
    #expect(found("let log = Logger(subsystem: \"Swirl\", category: \"X\")\nlog.debug(\"\\(url)\")").unmarked == ["url"])
    #expect(found("Logger(subsystem: \"Swirl\", category: \"X\").error(\"\\(url)\")").unmarked == ["url"])
    #expect(found(#"// logger.info("\(secret)")"#) == Findings())
    #expect(found("/* logger.info(\"\\(secret)\") */ let text = \"logger.info(\\(secret))\"") == Findings())
    #expect(found(#"print("Got \(name)")"#).reviewable == ["print("])
    #expect(found(#"let printed = sprint("x"); value.print("y")"#) == Findings())
    #expect(found(#"fatalError("No file at \(path)")"#).reviewable == ["fatalError: path"])
    #expect(found(#"precondition(count < 10, "Too many")"#) == Findings())
    #expect(found(#"let link = try! MagnetLink(text)"#).reviewable == ["try! MagnetLink(text)"])
  }

  @Test func findsWhatKotlinAndCLog() {
    func found(_ text: String, _ kind: String = "kt") -> Set<String> { Self.findings(in: text, kind: kind).reviewable }
    #expect(found(#"    Log.i("Swirl", "Ready")"#).isEmpty)
    #expect(found(#"    Log.w("Swirl", "Failed for $url")"#) == [#"Log.w("Swirl", "Failed for $url")"#])
    #expect(found(#"    Log.w("Swirl", "Failed: ${e.message}")"#) == [#"Log.w("Swirl", "Failed: ${e.message}")"#])
    #expect(found(#"    runCatching { x() }.onFailure { Log.e("Swirl", "Failed", it) }"#) == [#"Log.e("Swirl", "Failed", it)"#])
    #expect(found(#"    android.util.Log.d(TAG, message)"#) == [#"android.util.Log.d(TAG, message)"#])
    #expect(found(#"    Log.setLogLevel(Log.LOG_LEVEL_OFF)"#).isEmpty)
    #expect(found(#"    // Log.w("Swirl", "Failed for $url")"#).isEmpty)
    #expect(found(#"    e.printStackTrace()"#) == ["printStackTrace("])
    #expect(found(#"  __android_log_print(ANDROID_LOG_INFO, "Swirl", "%s", name);"#, "c") == ["__android_log_print("])
    #expect(found(#"  fprintf(stderr, "error: %s\n", message);"#, "c").isEmpty)
  }
}
