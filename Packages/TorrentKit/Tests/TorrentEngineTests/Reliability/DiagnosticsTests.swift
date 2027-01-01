import Foundation
import Testing
@testable import TorrentEngine

/// The diagnostics report that the person makes and shares themselves: it says enough to help, and never a name, an
/// address, a link or a path, however much of them the library and the settings hold.
@Suite("Diagnostics report", .timeLimit(.minutes(2)))
struct DiagnosticsTests {
  struct Sample {
    enum Choice { case first, second }
    enum Payload {
      case named(String)
      case counted(Int)
    }
    struct Nested {
      var limit: Int? = 42
      var secretToken = 99
      var missing: Int?
    }

    var name = "Alice’s Wi-Fi"
    var count = 3
    var link = URL(string: "https://alice.example/feed")!
    var gatewayAddress: UInt32 = 0xC0A8_0101
    var choice = Choice.second
    var payload = Payload.named("Alice")
    var counted = Payload.counted(7)
    var networks = ["Alice", "Bob"]
    var flag = true
    var nested = Nested()
  }

  @Test func onlyNumbersSwitchesAndChoicesAreShown() {
    #expect(
      DiagnosticsRedaction.lines(of: Sample()) == [
        "count: 3", "choice: second", "payload: named", "counted: counted", "counted.counted: 7", "networks: 2 items", "flag: yes", "nested.limit: 42",
      ])
  }

  @Test func problemsKeepOnlyTheirKind() {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let kind = "TestArea.Kind \(UUID().uuidString.prefix(6))"
    ProblemLog.note(.disk, kind: kind, at: now)
    ProblemLog.note(.disk, kind: kind, at: now.addingTimeInterval(30))
    let entry = ProblemLog.recent(now: now.addingTimeInterval(60)).first { $0.kind == ProblemLog.tidy(kind) }
    #expect(entry?.count == 2)
    #expect(entry?.first == now)
    #expect(ProblemLog.recent(within: 3600, now: now.addingTimeInterval(7200)).allSatisfy { $0.kind != ProblemLog.tidy(kind) })
    // Whatever a kind could carry besides letters and numbers goes.
    #expect(ProblemLog.tidy("NSURLErrorDomain -1009 https://alice.example/ä@b:1") == "NSURLErrorDomain -1009 httpsalice.exampleb1")
    #expect(ProblemLog.tidy(String(repeating: "x", count: 500)).count == 80)
    #expect(ProblemLog.tidy("/:@") == "unknown")
  }

  @Test func whatTheProcessHoldsIsCounted() throws {
    let before = ProcessResources.current()
    #if os(macOS) || os(Linux) || os(Android)
    #expect((before.resident ?? 0) > 0)
    #expect((before.threads ?? 0) > 0)
    #endif
    let folder = FileManager.default.temporaryDirectory.appending(path: "SwirlFiles-\(UUID().uuidString)", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    var handles: [FileHandle] = []
    for index in 0..<20 {
      let url = folder.appending(path: "\(index)")
      try Data([1]).write(to: url)
      handles.append(try FileHandle(forReadingFrom: url))
    }
    let during = ProcessResources.current()
    #expect((during.openFiles ?? 20) >= 20)
    for handle in handles { try handle.close() }
    #expect(ProcessResources.current().lines.first?.hasPrefix("Process: ") ?? true)
  }

  /// A library and settings full of names, addresses and links, and a report without any of them.
  @Test func theReportHasNoNamesAddressesOrLinks() async throws {
    let workspace = LoopbackTransferTests.Workspace()
    defer { workspace.cleanup() }
    let secretFolder = workspace.root.appending(path: "Alice Secret Folder", directoryHint: .isDirectory)
    let content = secretFolder.appending(path: "Alice Holiday Films", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: content, withIntermediateDirectories: true)
    try Data(repeating: 7, count: 300_000).write(to: content.appending(path: "Alice at the beach.mov"))
    var options = TorrentCreator.Options()
    options.pieceLength = 32 * 1024
    let torrent = try TorrentCreator().create(from: content, options: options)

    var configuration = SessionConfiguration(downloadDirectory: secretFolder)
    configuration.listenPort = UInt16.random(in: 40000...60000)
    configuration.dhtEnabled = false
    configuration.lpdEnabled = false
    configuration.queue.conditions.onlyNetworks = ["Alice Home Wi-Fi"]
    configuration.queue.conditions.avoidedNetworks = ["Alice Office"]
    let session = TorrentSession(configuration: configuration, databaseURL: workspace.root.appending(path: "library.sqlite"))
    defer { Task { await session.shutdown() } }
    await session.start()
    // Paused, so that nothing of it goes to the network.
    var adding = AddTorrentOptions()
    adding.startPaused = true
    let id = try await session.add(torrentFile: torrent, options: adding)
    await session.setLabels(id, ["Alice"])
    await session.addTracker(id, url: "http://tracker.alice-secret.example:6969/announce?passkey=alice")
    await session.addPeer(id, address: PeerAddress(host: "203.0.113.77", port: 6881))
    await session.addPeer(id, address: PeerAddress(host: "2001:db8::77", port: 6881))
    ProblemLog.note(.library, StorageError.io("Alice’s disk is gone", path: secretFolder.path))
    try await Task.sleep(for: .seconds(1))

    let text = DiagnosticsReport(sections: await session.diagnostics()).text
    await session.shutdown()
    #expect(text.contains("Memory") && text.contains("Transfers") && text.contains("Settings") && text.contains("Recent problems"))
    #expect(text.contains("In all: 1"))
    #expect(text.contains("library: TorrentEngine.StorageError"))
    for planted in [
      "alice", "Alice", "203.0.113.77", "2001:db8", "tracker.", "passkey", "Holiday", "beach", workspace.root.path, "/Users/", "/private/", "/var/",
      "/tmp/", "://", "magnet:", id.rawValue,
    ] {
      #expect(!text.contains(planted), "The report shows “\(planted)”")
    }
    let patterns = [
      #"\b\d{1,3}(\.\d{1,3}){3}\b"#,  // IPv4 addresses
      #"\b[0-9a-fA-F]{1,4}(:[0-9a-fA-F]{0,4}){2,7}\b"#,  // IPv6 addresses
      #"[0-9a-fA-F]{32,}"#,  // info hashes
      #"[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+"#,  // email addresses
    ]
    for pattern in patterns {
      let expression = try NSRegularExpression(pattern: pattern)
      let found = expression.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)).map { (text as NSString).substring(with: $0.range) }
      #expect(found == nil, "The report has “\(found ?? "")”")
    }
  }
}
