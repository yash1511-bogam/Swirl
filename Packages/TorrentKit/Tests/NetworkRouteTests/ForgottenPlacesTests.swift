import Foundation
import Testing

/// A rule that covers only some traffic gives false safety, so this reads the apps' and the engine's sources and fails
/// when something opens a connection, listens, looks a name up or starts another program without the route. What still does is
/// listed in `allowed` place by place: a pattern in one file, as many times as it's there, with how it follows the route or why
/// it never leaves this device. One more of it anywhere in that file fails until it's judged and listed too, and whoever makes a
/// place ask the route takes it out.
@Suite("Forgotten places", .timeLimit(.minutes(5)))
struct ForgottenPlacesTests {
  /// What the sources are read for, by the short name that `allowed` uses.
  struct Pattern: Sendable {
    let name: String
    let expression: String

    init(_ name: String, _ expression: String) {
      self.name = name
      self.expression = expression
    }
  }

  /// A place that looks as if it went around the route, how many times it's in its file, and why it doesn't.
  struct Place: Sendable {
    let file: String
    let pattern: String
    let count: Int
    let why: String

    init(_ file: String, _ pattern: String, _ count: Int, _ why: String) {
      self.file = file
      self.pattern = pattern
      self.count = count
      self.why = why
    }
  }

  /// Where traffic starts without asking the route itself, and the way it follows it all the same.
  static let allowed: [Place] = [
    // The apps.
    Place(
      "App/Integration/Updates/UpdateController.swift", "SPUUpdater(", 1,
      "Sparkle loads by itself: it only checks and downloads while .appUpdates goes direct (updater(_:mayPerform:)), and stops when that changes."),
    Place(
      "App/Views/Player/PlayerAsset.swift", "AVURLAsset(url:", 1,
      "The one place the players get what they open: on this device as it is, the web only as the relay's player URL (.playback)."),
    Place(
      "iOS/App/Integration/BackgroundDownloads.swift", "URLSession(", 1,
      "iOS's own background downloads: parts are lent only while .webDownloads goes direct (WebDownloadStore.systemCanLoad), and taken back once it doesn't (followRoute)."),
    Place(
      "iOS/App/Integration/BackgroundUploads.swift", "URLSession(", 1,
      "iOS's own background uploads to the cloud: the system only gets parts while .cloud goes direct (isRouteDirect), and they're taken back once it doesn't."),

    // libcurl and the Linux shims.
    Place(
      "Packages/TorrentKit/Sources/CCurl/ccurl.c", "curl_easy_perform(", 2,
      "FTP everywhere, and pinned HTTPS on Android: straight there only while the way is direct (FTPWay, .ftp or .cloud), otherwise CURLOPT_PROXY with RelayAccess.socksURL."),
    Place("Packages/TorrentKit/Sources/CCurl/curl_android.h", "curl_easy_perform(", 1, "curl's declarations for Android, used by ccurl.c."),
    Place(
      "Packages/TorrentKit/Sources/CCurl/tracker.c", "curl_easy_perform(", 1,
      "HTTP trackers on Android and Linux: to the address looked up the route's way, bound to the route's interface before it connects (TrackerHTTP+Curl.swift). Through a proxy they don't come here."),
    Place(
      "Packages/TorrentKit/Linux/CLinux/CLinux.c", "socket(", 1,
      "A netlink socket to the kernel, which says when interfaces and routes change. Nothing leaves this device."),
    Place(
      "Packages/TorrentKit/Linux/CLinux/ToolGuard.c", "exec(", 2,
      "Swirl Server's guard starts FFmpeg, QuickJS or yt-dlp only once their web inputs go through the relay, and with TCP only to the relay's port, or no network at all (Landlock, seccomp, a namespace)."),

    // Cloud.
    Place(
      "Packages/TorrentKit/Sources/CloudStorage/CloudPlayback.swift", "NWListener(", 1,
      "A server on 127.0.0.1 for the player. What it loads goes through the drive, which follows the route."),
    Place(
      "Packages/TorrentKit/Sources/CloudStorage/Drives/SSHSession.swift", "Process(", 2,
      "The Mac's ssh for SFTP, after SSHSession.way asked .sftp's route: straight there only while that's direct, otherwise a RelayTicket in its ProxyCommand; and a server program on this Mac for tests (direct)."),
    Place(
      "Packages/TorrentKit/Sources/CloudStorage/Drives/SSHHop.swift", "Process(", 1,
      "ssh-agent and ssh-add for the key, which only talk to each other through a socket in a private folder on this Mac."),
    Place(
      "Packages/TorrentKit/Sources/CloudStorage/SecureShell/ServerKey.swift", "Process(", 1,
      "Reads a server's key after SSHSession.way asked .sftp's route: ssh-keyscan only while that's direct, otherwise ssh with the relay's ticket, ended once the way changes."),

    // Video and audio.
    Place("Packages/TorrentKit/Sources/MediaKit/MediaFile.swift", "AVURLAsset(url:", 1, "Only files on this device: any other address is refused."),
    Place(
      "Packages/TorrentKit/Sources/MediaKit/MediaRunner.swift", "Process(", 2,
      "Command.start, which every tool goes through with the environment its rights give (environment(_:): the relay's variables, the sandbox's one address), and play(_:) for files on this device only."),
    Place(
      "Packages/TorrentKit/Sources/MediaKit/MediaRunner.swift", "Command.start(", 2,
      "yt-dlp the way .mediaTools goes (environment(.web) and wayArguments, through the relay), and FFmpeg looking at a file the app serves on 127.0.0.1 (environment(.local))."),
    Place("Packages/TorrentKit/Sources/MediaKit/MediaTools.swift", "Command.run(", 2, "ditto, which unpacks the tools on this Mac. Nothing connects."),
    Place(
      "Packages/TorrentKit/Sources/MediaKit/MediaPipeline.swift", "ProcessChild(", 1,
      "FFmpeg's steps, each with the environment MediaRunner gave it: the relay's variables for what it fetches, and the sandbox's or guard's one address (SWIRL_ADDRESS)."),
    Place(
      "Packages/TorrentKit/Sources/MediaKit/ProcessChild.swift", "posix_spawn(", 2,
      "The engine's own starter for a pipeline's steps, one call for Android and one for the others, with exactly the environment MediaPipeline hands it."),
    Place(
      "Packages/TorrentKit/Sources/MediaKit/Playback/LivePlayback.swift", "NWListener(", 1, "A server on 127.0.0.1 for the player."),
    Place(
      "Packages/TorrentKit/Sources/MediaKit/Playback/LivePlayback.swift", "URLSession.shared", 1,
      "It only reads what the app serves on 127.0.0.1, to find a video's index."),

    // Remote control.
    Place(
      "Packages/TorrentKit/Sources/RemoteKit/Apple/TLS.swift", "NWConnection(", 1,
      "TLSConnector, after RemoteRoute.connecting asked .remoteControl's way: bound to its interface or through the relay's CONNECT (RemoteRoute.apply), and ended by a RouteWatch from before it starts."),
    Place(
      "Packages/TorrentKit/Sources/RemoteKit/Apple/TLS.swift", "NWListener(", 1,
      "RemoteListener, after RemoteRoute.listening: everywhere while .remoteControl goes direct, only on its interface while bound, never through the proxy; it stops with its connections once the way changes."),
    Place(
      "Packages/TorrentKit/Sources/RemoteKit/Apple/RemoteBrowser.swift", "NWBrowser(", 1,
      "Finding servers nearby, after RemoteRoute.browsing: everywhere while .remoteControl goes direct, only on its interface while bound, never through the proxy; ended once the way changes."),
    Place(
      "Packages/TorrentKit/Sources/RemoteKit/Linux/SocketListener.swift", "socket(", 2,
      "Swirl Server's listener on the addresses its owner set in server.toml, and SocketConnector for the command line `swirl`, which connects where it's told."),
    Place(
      "Packages/TorrentKit/Sources/RemoteKit/Linux/SocketListener.swift", "getaddrinfo(", 1,
      "SocketConnector looks up the name that the command line `swirl` was told to connect to."),
    Place(
      "Packages/TorrentKit/Sources/RemoteKit/Streams.swift", "URLSession(", 1,
      "Remote control's streams only read what the engine serves on 127.0.0.1 or ::1 of the server itself (RemoteStreamSource.loopback)."),

    // The engine.
    Place(
      "Packages/TorrentKit/Sources/TorrentEngine/Network/NetworkMonitor.swift", "socket(", 1,
      "Asks the system which address traffic would leave from. The socket never sends."),
    Place(
      "Packages/TorrentKit/Sources/TorrentEngine/PortMapping/Gateway.swift", "socket(", 1,
      "LocalSource asks the system which address goes toward the router: the socket is bound to the policy's interface and never sends."),
    Place(
      "Packages/TorrentKit/Sources/TorrentEngine/Network/PeerListener.swift", "NWListener(", 1,
      "Incoming peers: NetworkFactory, after RoutedNetworkPolicy. Bound to the route's interface, off through a proxy."),
    Place(
      "Packages/TorrentKit/Sources/TorrentEngine/Network/TCPChannel.swift", "NWConnection(", 1,
      "Outgoing peers: NetworkFactory, after RoutedNetworkPolicy. Through a proxy, ProxiedChannel instead."),
    Place(
      "Packages/TorrentKit/Sources/TorrentEngine/Network/UDPSocket.swift", "socket(", 1,
      "DHT, UDP trackers, LPD: NetworkFactory, after RoutedNetworkPolicy, bound to its interface. Through a proxy, ProxyDatagrams."),
    Place(
      "Packages/TorrentKit/Sources/TorrentEngine/Trackers/TrackerHTTP+Connection.swift", "NWConnection(", 1,
      "HTTP trackers over each kind of address on Apple's systems: the factory's decision, bound to its interface and adopted, so it closes when the route changes. Through a proxy they don't come here."),
    Place("Packages/TorrentKit/Sources/TorrentEngine/Streaming/StreamServer.swift", "NWListener(", 1, "A server on 127.0.0.1 for the player."),

    // Android.
    Place("Android/Bridge/kotlin/app/swirl/bridge/ToolService.kt", "java.net.Socket", 1, "The import for the probe below."),
    Place(
      "Android/Bridge/kotlin/app/swirl/bridge/ToolService.kt", "Socket(", 1,
      "The isolated process's probe for MediaSandboxTest: it only tries 127.0.0.1, and Android refuses that there."),
    Place(
      "Android/Bridge/kotlin/app/swirl/bridge/ToolService.kt", "DatagramSocket(", 1,
      "The same probe's UDP socket, which never sends, and which Android refuses in the isolated process."),
    Place("Android/app/src/main/kotlin/app/bitrig/swirl/player/PlaybackService.kt", "DefaultDataSource", 2, "The import, and its use below."),
    Place(
      "Android/app/src/main/kotlin/app/bitrig/swirl/player/PlaybackService.kt", "ExoPlayer.Builder(", 1,
      "The one player. What it loads from a web address goes through RoutedDataSource, the way .playback goes."),
    Place(
      "Android/app/src/main/kotlin/app/bitrig/swirl/system/RoutedHttp.kt", "HttpURLConnection", 6,
      "The one place Kotlin opens web connections: on the route's network, through the relay as proxy, or not at all."),
    Place(
      "Android/app/src/main/kotlin/app/bitrig/swirl/system/RoutedHttp.kt", "openConnection(", 4,
      "The same connections: the route's network's own openConnection, or the URL's through the relay."),
    Place(
      "Android/app/src/main/kotlin/app/bitrig/swirl/engine/remote/Link.kt", "java.net.Socket", 2, "The imports of Socket and SocketTimeoutException for TlsLink."),
    Place(
      "Android/app/src/main/kotlin/app/bitrig/swirl/engine/remote/Link.kt", "Socket(", 1,
      "Remote control's connections, the way RouteNetwork says for .remoteControl: bound to its network with names looked up there, through the relay on 127.0.0.1, or not at all."),
    Place(
      "Android/app/src/main/kotlin/app/bitrig/swirl/engine/remote/Keys.kt", "java.net.Socket", 1,
      "Only the type in the trust and key managers' methods, for Link.kt's TLS. Nothing connects here."),
    Place(
      "Android/app/src/main/kotlin/app/bitrig/swirl/engine/remote/Discovery.kt", "NsdManager", 14,
      "Finding servers nearby (NsdManager), the way RouteNetwork says for .remoteControl: on every network while direct, only on its network from Android 13 on while bound, otherwise not at all."),

    // Programs of their own for Android's tools.
    Place("Scripts/mobile-tools/javascript.c", "socket(", 1, "A local socket that only this app reaches, for scripts of sites."),
    Place(
      "Scripts/mobile-tools/sandbox.c", "socket(", 2,
      "FFmpeg on Android: the local socket of the app's sandbox, and connections only to Swirl's relay on 127.0.0.1, which goes the route."),
    Place(
      "Scripts/mobile-tools/toolsandbox.c", "fork(", 1,
      "Starts FFmpeg in Android's isolated process, which can't make connections: what it fetches comes through sandbox.c from the relay."),
    Place("Scripts/mobile-tools/toolsandbox.c", "exec(", 1, "The same start of FFmpeg in the isolated process."),
    Place(
      "Scripts/mobile-tools/ytdlp-sandbox.c", "fork(", 1,
      "Starts FFmpeg or QuickJS for yt-dlp in the isolated process, through their own stand-ins, which can't make connections either."),
    Place("Scripts/mobile-tools/ytdlp-sandbox.c", "exec(", 1, "The same start of FFmpeg or QuickJS for yt-dlp."),
    Place(
      "Scripts/mobile-tools/ytdlp-sandbox.c", "socket(", 2,
      "The app's local socket for the isolated process, and connections only to Swirl's relay on 127.0.0.1, which goes the route."),

    // Swirl Server and the command line.
    Place("Server/CommandLine/SwirlCLI/Connection.swift", "socket(", 1, "The command line's Unix socket to the server on this computer."),
    Place("Server/Sources/SwirlServer/CommandLineSocket.swift", "socket(", 1, "The Unix socket of the command line `swirl`, on this computer."),
    Place(
      "Server/Sources/SwirlServer/ConnectionCommands.swift", "exec(", 1,
      "`swirl-server connections` runs the command line `swirl` beside it in its place, which talks to the server on this computer."),
    Place("Server/Sources/SwirlServer/RemoteControlSocket.swift", "socket(", 2, "The Unix socket of `swirl-server pair` and `devices`, on this computer, both ends."),
    Place(
      "Server/Sources/SwirlServer/Posix.swift", "socket(", 3,
      "The server's own listeners on the addresses its owner set (status, streaming, compatibility), connections to its engines and its status on this computer, and systemd's Unix socket."),
    Place(
      "Server/Sources/SwirlServer/Posix.swift", "posix_spawn(", 1,
      "Posix.spawn, the server's one starter, with only the descriptors it's handed. Each of its callers is listed by itself."),
    Place(
      "Server/Sources/SwirlServer/PersonEngine.swift", "Posix.spawn(", 1,
      "A person's engine: Swirl Server itself, which asks the route for everything it connects."),
    Place(
      "Server/Sources/SwirlServer/RemoteConverting.swift", "Posix.spawn(", 1,
      "FFmpeg through Swirl's guard for a player, reading only the server's own stream on this computer (SWIRL_ADDRESS=localhost)."),
    Place(
      "Server/Sources/SwirlServer/ServerKey.swift", "Posix.spawn(", 1,
      "systemd-ask-password, which asks the owner for the key's passphrase on this computer."),
    Place(
      "Server/Sources/SwirlServer/ToolIsolation.swift", "Posix.spawn(", 1,
      "Asks Swirl's guard what the kernel allows (--swirl-isolation): it starts no tool and connects nowhere."),
    Place(
      "Server/Sources/SwirlServer/WebPage.swift", "socket(", 2,
      "Only its own socket(_:host:peer:now:), the answer to GET /api/socket that turns a request into a WebSocket. Nothing connects or listens here."),
  ]

  /// Folders with what ships. Tests, the stand-ins for Apple's frameworks and the route itself aren't in them or are left out,
  /// and so is Swirl Server's web page (Server/Web), whose requests are the browser's, back to the server it came from.
  static let folders = [
    "App", "iOS", "Shared", "Widget Extension", "Share Extension", "Safari Extension", "Safari Web Extension", "Media Service", "Packages/TorrentKit/Sources",
    "Android/Bridge/Sources", "Android/Bridge/kotlin", "Android/app/src/main", "Scripts", "Server/Sources", "Server/CommandLine", "Server/Compatibility",
    "Packages/TorrentKit/Linux",
  ]

  /// Other programs connect by themselves, so whatever starts one has to hand it the route too: the relay's variables, a sandbox
  /// with one address, or no network at all.
  static let startedPrograms: [Pattern] = [
    Pattern("Process(", #"(?<![A-Za-z0-9_])Process\("#), Pattern("NSTask", #"(?<![A-Za-z0-9_])NSTask(?![A-Za-z0-9_])"#),
    Pattern("posix_spawn(", #"(?<![A-Za-z0-9_])posix_spawnp?\("#), Pattern("fork(", #"(?<![A-Za-z0-9_.])v?fork\("#),
    Pattern("exec(", #"(?<![A-Za-z0-9_.])exec(?:l|le|lp|v|ve|vp|vpe)\("#),
  ]

  static let swiftOnly: [Pattern] = [
    Pattern("URLSession(", #"(?<![A-Za-z0-9_])URLSession\("#), Pattern("URLSession.shared", #"URLSession\.shared"#), Pattern("NWConnection(", #"NWConnection\("#),
    Pattern("NWListener(", #"NWListener\("#), Pattern("NWBrowser(", #"NWBrowser\("#), Pattern("NWConnectionGroup(", #"NWConnectionGroup\("#),
    Pattern("NWEthernetChannel(", #"NWEthernetChannel\("#), Pattern("socket(", #"(?<![A-Za-z0-9_.])(?<!case )socket\("#), Pattern("getaddrinfo(", #"getaddrinfo\("#),
    Pattern("gethostbyname", #"gethostbyname"#), Pattern("DNSService", #"DNSService[A-Za-z]*\("#), Pattern("CFStreamCreatePairWithSocket", #"CFStreamCreatePairWithSocket"#),
    Pattern("getStreamsToHost", #"getStreamsToHost"#), Pattern("AVURLAsset(url:", #"AVURLAsset\(url:"#), Pattern("AVPlayer(url:", #"AVPlayer\(url:"#),
    Pattern("AVPlayerItem(url:", #"AVPlayerItem\(url:"#), Pattern("AVAsset(url:", #"AVAsset\(url:"#), Pattern("SPUUpdater(", #"SPUUpdater\("#),
    Pattern("SPUStandardUpdaterController(", #"SPUStandardUpdaterController\("#), Pattern("WKWebView(", #"WKWebView\("#),
    Pattern("LPMetadataProvider(", #"LPMetadataProvider\("#), Pattern("AsyncImage(", #"AsyncImage\("#), Pattern("NSURLConnection", #"NSURLConnection"#),
    Pattern("AVAssetDownloadURLSession", #"AVAssetDownloadURLSession"#), Pattern("NSImage(contentsOf:", #"NSImage\(contentsOf:"#),
    Pattern("contentsOf: URL(string:", #"(?:Data|NSData|String|NSString|NSDictionary|NSArray|XMLParser)\(contentsOf: *URL\(string:"#),
    // The starters of the engine and of Swirl Server, which hand the programs their environment.
    Pattern("Command.run(", #"(?<![A-Za-z0-9_])Command\.run\("#), Pattern("Command.start(", #"(?<![A-Za-z0-9_])Command\.start\("#),
    Pattern("ProcessChild(", #"(?<![A-Za-z0-9_])ProcessChild\("#), Pattern("Posix.spawn(", #"(?<![A-Za-z0-9_])Posix\.spawn\("#),
  ]
  static let swift: [Pattern] = swiftOnly + startedPrograms
  static let cOnly: [Pattern] = [
    Pattern("socket(", #"(?<![A-Za-z0-9_.])socket\("#), Pattern("getaddrinfo(", #"getaddrinfo\("#), Pattern("gethostbyname", #"gethostbyname"#),
    Pattern("curl_easy_perform(", #"curl_easy_perform\("#), Pattern("system(", #"(?<![A-Za-z0-9_.])system\("#), Pattern("popen(", #"(?<![A-Za-z0-9_.])popen\("#),
  ]
  static let c: [Pattern] = cOnly + startedPrograms
  static let kotlin: [Pattern] = [
    Pattern("HttpURLConnection", #"HttpURLConnection"#), Pattern("openConnection(", #"openConnection\("#), Pattern("java.net.Socket", #"java\.net\.Socket"#),
    Pattern("Socket(", #"(?<![A-Za-z0-9_.])Socket\("#), Pattern("ServerSocket(", #"(?<!Local)ServerSocket\("#), Pattern("DatagramSocket(", #"DatagramSocket\("#),
    Pattern("MulticastSocket(", #"MulticastSocket\("#), Pattern("InetAddress.getByName", #"InetAddress\.getByName"#),
    Pattern("InetAddress.getAllByName", #"InetAddress\.getAllByName"#), Pattern("OkHttpClient", #"OkHttpClient"#), Pattern("DefaultHttpDataSource", #"DefaultHttpDataSource"#),
    Pattern("openStream(", #"openStream\("#), Pattern("WebView(", #"WebView\("#), Pattern("DownloadManager", #"DownloadManager"#), Pattern("NsdManager", #"NsdManager"#),
    // A player loads what it's given by itself, unless its data source follows the route, and image loaders do the same.
    Pattern("ExoPlayer.Builder(", #"ExoPlayer\.Builder\("#), Pattern("DefaultDataSource", #"DefaultDataSource"#),
    Pattern("HttpDataSource", #"(?:OkHttp|Cronet|HttpEngine)DataSource"#), Pattern("MediaPlayer(", #"(?<![A-Za-z0-9_.])MediaPlayer\("#),
    Pattern("AsyncImage(", #"AsyncImage\("#), Pattern("rememberAsyncImagePainter", #"rememberAsyncImagePainter"#), Pattern("ImageLoader(", #"ImageLoader\("#),
    Pattern("coil.", #"(?<![A-Za-z0-9_])coil3?\."#), Pattern("Glide.", #"Glide\."#), Pattern("Picasso", #"Picasso"#),
    Pattern("URL().read", #"URL\([^)]*\)\.read(?:Text|Bytes)\("#), Pattern("HttpClient(", #"HttpClient\("#), Pattern("Retrofit", #"Retrofit"#),
    Pattern("bindProcessToNetwork", #"bindProcessToNetwork"#),
    // Programs that are started connect by themselves too.
    Pattern("ProcessBuilder(", #"(?<![A-Za-z0-9_])ProcessBuilder\("#), Pattern("Runtime.exec(", #"getRuntime\(\)\.exec\("#),
  ]
  /// Safari's extensions load pages' links themselves, so a request of their own would go around the route.
  static let javaScript: [Pattern] = [
    Pattern("fetch(", #"(?<![A-Za-z0-9_$])fetch\("#), Pattern("XMLHttpRequest", #"XMLHttpRequest"#), Pattern("WebSocket(", #"(?<![A-Za-z0-9_$])WebSocket\("#),
    Pattern("EventSource(", #"(?<![A-Za-z0-9_$])EventSource\("#), Pattern("sendBeacon(", #"sendBeacon\("#), Pattern("importScripts(", #"importScripts\("#),
  ]

  /// A pattern, ready to match.
  struct Compiled {
    let name: String
    let expression: NSRegularExpression
  }

  /// The repository, from where this file is. Nil where the sources aren't there, such as on a phone.
  static let root: URL? = {
    let root = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
      .deletingLastPathComponent().deletingLastPathComponent()
    return FileManager.default.fileExists(atPath: root.appending(path: "Docs/ARCHITECTURE.md").path) ? root : nil
  }()

  static func patterns(for file: String) -> [Pattern]? {
    switch (file as NSString).pathExtension {
    case "swift": swift
    case "c", "h", "m": c
    case "kt", "java": kotlin
    case "js", "mjs": javaScript
    default: nil
    }
  }

  static func compiled(_ patterns: [Pattern]) throws -> [Compiled] {
    try patterns.map { Compiled(name: $0.name, expression: try NSRegularExpression(pattern: $0.expression)) }
  }

  /// Leaves out comments: a `//` that isn't part of an address such as `https://`, and the lines of a `/* … */`.
  static func code(_ line: String) -> String {
    let trimmed = line.trimmingCharacters(in: .whitespaces)
    if trimmed.hasPrefix("*") || trimmed.hasPrefix("/*") { return "" }
    var previous: Character = " ", index = line.startIndex
    while index < line.endIndex {
      let next = line.index(after: index)
      if line[index] == "/", next < line.endIndex, line[next] == "/", previous != ":" { return String(line[..<index]) }
      previous = line[index]
      index = next
    }
    return line
  }

  /// How many times each pattern is in the code of a text, by its name. Comments don't count.
  static func count(in text: String, _ patterns: [Compiled]) -> [String: Int] {
    var hits: [String: Int] = [:]
    for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
      let content = Self.code(String(line))
      guard !content.isEmpty else { continue }
      let range = NSRange(content.startIndex..., in: content)
      for pattern in patterns {
        let matches = pattern.expression.numberOfMatches(in: content, range: range)
        if matches > 0 { hits[pattern.name, default: 0] += matches }
      }
    }
    return hits
  }

  /// What each file does that opens connections or starts programs, by its path in the repository, and how often.
  static func scan(_ root: URL) throws -> [String: [String: Int]] {
    var ready: [String: [Compiled]] = [:]
    var found: [String: [String: Int]] = [:]
    for folder in folders {
      let base = root.appending(path: folder)
      guard let files = FileManager.default.enumerator(at: base, includingPropertiesForKeys: nil) else { continue }
      for case let file as URL in files {
        let path = String(file.path.dropFirst(root.path.count + 1))
        let parts = path.split(separator: "/")
        guard !parts.contains(where: { ["Tests", "UITests", "test", "build", ".build"].contains($0) }),
          !path.hasPrefix("Packages/TorrentKit/Sources/NetworkRoute/"), let patterns = Self.patterns(for: path),
          let text = try? String(contentsOf: file, encoding: .utf8)
        else { continue }
        let kind = (path as NSString).pathExtension
        let expressions = try ready[kind] ?? Self.compiled(patterns)
        ready[kind] = expressions
        let hits = Self.count(in: text, expressions)
        if !hits.isEmpty { found[path] = hits }
      }
    }
    return found
  }

  /// What the sources and the list disagree on.
  struct Mismatches: Equatable {
    /// Places that aren't listed, or more of them than the list says.
    var unlisted: [String] = []
    /// Places on the list that aren't there as often anymore.
    var stale: [String] = []
  }

  static func mismatches(found: [String: [String: Int]], allowed: [Place]) -> Mismatches {
    var listed: [String: [String: Int]] = [:]
    for place in allowed { listed[place.file, default: [:]][place.pattern, default: 0] += place.count }
    var result = Mismatches()
    for (file, hits) in found {
      for (pattern, count) in hits where count > listed[file]?[pattern] ?? 0 {
        result.unlisted.append("\(file) \(pattern): found \(count), listed \(listed[file]?[pattern] ?? 0)")
      }
    }
    for (file, places) in listed {
      for (pattern, count) in places where found[file]?[pattern] ?? 0 < count {
        result.stale.append("\(file) \(pattern): found \(found[file]?[pattern] ?? 0), listed \(count)")
      }
    }
    result.unlisted.sort()
    result.stale.sort()
    return result
  }

  @Test(.enabled(if: ForgottenPlacesTests.root != nil)) func everyConnectionAsksTheRoute() throws {
    let found = try Self.scan(try #require(Self.root))
    let result = Self.mismatches(found: found, allowed: Self.allowed)
    #expect(
      result.unlisted.isEmpty,
      "These connect, listen, look names up or start programs without the route. Make them ask NetworkRouter (or RoutedURLSession, LocalRelay), or list each place with why in `allowed`: \(result.unlisted)"
    )
    #expect(result.stale.isEmpty, "These aren't there as often as `allowed` says anymore: lower the count, or take them out: \(result.stale)")
  }

  /// Each entry names a pattern that its file is read for, once, with a reason.
  @Test func everyPlaceIsListedOnceWithItsReason() {
    var seen = Set<String>()
    for place in Self.allowed {
      let names = Self.patterns(for: place.file)?.map(\.name) ?? []
      #expect(names.contains(place.pattern), "\(place.file) isn't read for \(place.pattern)")
      #expect(place.count > 0 && !place.why.isEmpty, "\(place.file) \(place.pattern) needs a count and a reason")
      #expect(seen.insert(place.file + " " + place.pattern).inserted, "\(place.file) \(place.pattern) is listed twice")
    }
  }

  @Test func countsEachPlace() throws {
    let listed = [Place("App/Example.swift", "NWConnection(", 1, "One connection, after the route.")]
    #expect(Self.mismatches(found: ["App/Example.swift": ["NWConnection(": 1]], allowed: listed) == Mismatches())
    // A second one in the same file isn't covered by the first.
    #expect(Self.mismatches(found: ["App/Example.swift": ["NWConnection(": 2]], allowed: listed).unlisted == ["App/Example.swift NWConnection(: found 2, listed 1"])
    // Nor is another kind of place in it.
    #expect(
      Self.mismatches(found: ["App/Example.swift": ["NWConnection(": 1, "Process(": 1]], allowed: listed)
        == Mismatches(unlisted: ["App/Example.swift Process(: found 1, listed 0"]))
    // One that's gone has to leave the list.
    #expect(Self.mismatches(found: [:], allowed: listed) == Mismatches(stale: ["App/Example.swift NWConnection(: found 0, listed 1"]))
    // Every one counts, and what's in a comment doesn't.
    let patterns = try Self.compiled(Self.swift)
    let text = "let a = NWConnection(to: one, using: .tcp)\nlet b = NWConnection(to: two, using: .tcp)  // NWConnection(again)"
    #expect(Self.count(in: text, patterns) == ["NWConnection(": 2])
  }

  @Test func findsWhatItLooksFor() throws {
    let patterns = try Self.compiled(Self.swift)
    func finds(_ line: String) -> Bool { !Self.count(in: line, patterns).isEmpty }
    #expect(finds("let (data, _) = try await URLSession.shared.data(from: URL(string: \"https://example.com\")!)"))
    #expect(finds("    let fd = socket(AF_INET, SOCK_DGRAM, 0)"))
    #expect(finds("let connection = NWConnection(host: host, port: port, using: .tcp)"))
    #expect(!finds("let socket = UDPSocket(port: 0)"))
    #expect(!finds("  case socket(UDPSocket)"))
    #expect(!finds("let web = RoutedURLSession(.web, delegate: delegate)"))
    #expect(!finds("/// Opens one with `URLSession(configuration:)`."))
    #expect(!finds(" * NWConnection(to:using:) in a block comment"))
    #expect(!finds("let x = 1  // NWListener(using:) later"))
    #expect(finds("AsyncImage(url: info.thumbnail)"))
    #expect(finds("let data = try Data(contentsOf: URL(string: \"https://example.com/a.torrent\")!)"))
    #expect(!finds("let data = try Data(contentsOf: file)"))
    #expect(!finds("let asset = try await PlayerAsset.make(for: address)"))
    // Programs that are started connect by themselves.
    #expect(finds("    let process = Process()"))
    #expect(finds("    let task = Foundation.Process()"))
    #expect(finds("    let status = posix_spawn(&id, path, &actions, &attributes, &arguments, &variables)"))
    #expect(finds("    child = try ProcessChild(step, inputs: inputs, output: output, errors: errors[1], environment: step.environment, folder: folder)"))
    #expect(finds("    try await Command.run(\"/usr/bin/ditto\", [\"-xk\", archive.path, folder.path])"))
    #expect(finds("      pid = try Posix.spawn(executable, [\"engine\"], environment: environment, descriptors: [])"))
    #expect(!finds("    posix_spawn_file_actions_init(&actions)"))
    #expect(!finds("    let name = ProcessInfo.processInfo.processName"))
    #expect(!finds("enum SharedCommand: Codable, Sendable, Hashable {"))
  }

  /// What Kotlin uses to load: Java's connections, players and image loaders, but not what goes through RoutedHttp.
  @Test func findsWhatKotlinLoadsWith() throws {
    let patterns = try Self.compiled(Self.kotlin)
    func finds(_ line: String) -> Bool { !Self.count(in: line, patterns).isEmpty }
    #expect(finds("    val connection = URL(address).openConnection() as HttpURLConnection"))
    #expect(finds("    val player = ExoPlayer.Builder(this)"))
    #expect(finds("    val sources = DefaultDataSource.Factory(context)"))
    #expect(finds("    val text = URL(feed).readText()"))
    #expect(finds("  AsyncImage(model = item.thumbnail, contentDescription = null)"))
    #expect(finds("import coil3.compose.AsyncImage"))
    #expect(finds("    val player = MediaPlayer()"))
    #expect(finds("    val server = ServerSocket(0)"))
    #expect(finds("    val server = java.net.ServerSocket(port)"))
    #expect(finds("    val process = ProcessBuilder(\"ffmpeg\", \"-i\", input).start()"))
    #expect(finds("    Runtime.getRuntime().exec(arrayOf(\"sh\", \"-c\", command))"))
    // Android's local sockets reach only this device.
    #expect(!finds("    val socket = runCatching { LocalServerSocket(NAME) }.getOrNull() ?: return"))
    #expect(!finds("    val text = File(path).readText()"))
    #expect(!finds("    val isWhole = RoutedHttp.load(context, TrafficKind.Thumbnails, URL(address)) { connection ->"))
    #expect(!finds("        .setUri(found.uri())"))
    #expect(!finds(" * Files and content of other apps never come here: `DefaultDataSource` reads those itself."))
    #expect(!finds("    val id = android.os.Process.myPid()"))
  }

  /// What C starts: the shims' and the mobile tools' own programs.
  @Test func findsWhatCStarts() throws {
    let patterns = try Self.compiled(Self.c)
    func finds(_ line: String) -> Bool { !Self.count(in: line, patterns).isEmpty }
    #expect(finds("  pid_t child = fork();"))
    #expect(finds("    execve(path, arguments, environment);"))
    #expect(finds("  int status = posix_spawn(&pid, path, &actions, NULL, argv, envp);"))
    #expect(finds("  system(command);"))
    #expect(finds("  FILE *out = popen(command, \"r\");"))
    #expect(!finds("  posix_spawn_file_actions_init(&actions);"))
    #expect(!finds("  int forked = isfork(child);"))
    #expect(!finds("// execve(path, …) runs it"))
  }

  /// What Safari's extensions could load with by themselves.
  @Test func findsWhatJavaScriptLoadsWith() throws {
    let patterns = try Self.compiled(Self.javaScript)
    func finds(_ line: String) -> Bool { !Self.count(in: line, patterns).isEmpty }
    #expect(finds("  const answer = await fetch(url, { method: \"POST\" });"))
    #expect(finds("  const answer = await globalThis.fetch(url);"))
    #expect(finds("  const request = new XMLHttpRequest();"))
    #expect(finds("  const live = new WebSocket(\"wss://example.com/live\");"))
    #expect(finds("  const events = new EventSource(\"/events\");"))
    #expect(finds("  navigator.sendBeacon(\"/seen\", data);"))
    #expect(!finds("  browser.runtime.sendNativeMessage(\"app.bitrig.swirl\", message);"))
    #expect(!finds("  prefetch(link);"))
    #expect(!finds("  // fetch(url) is for the app to do"))
    #expect(!finds("  const link = \"https://example.com/a.torrent\";"))
  }
}
