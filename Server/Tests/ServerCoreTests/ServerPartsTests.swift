import Foundation
import Testing

@testable import ServerCore

#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

@Suite("Numbers for monitoring")
struct MetricsTests {
  /// What an engine's events look like, full of names, folders, addresses and messages that may never reach the numbers.
  static var update: [String: Any] {
    [
      "torrents": [
        [
          "id": "a1b2", "name": "Anna's Holiday 2026", "activity": "downloading", "savePath": "/srv/swirl/anna/Holiday",
          "trackerHosts": ["tracker.example.org"], "errorMessage": "Couldn't reach 203.0.113.9", "labels": ["Family"], "isComplete": false,
        ],
        ["id": "c3d4", "name": "Secret.Project.mkv", "activity": "seeding", "isComplete": true],
        ["id": "e5f6", "name": "x", "activity": "Robert'); DROP TABLE torrents;--"],
      ],
      "statistics": [
        "downloadRate": 1234.5, "uploadRate": 99, "allTimeDownloaded": 5_000_000_000, "allTimeUploaded": 7, "connectedPeers": 40,
        "dhtNodesIPv4": 300, "dhtNodesIPv6": 12, "isListening": true, "route": ["problems": [["message": "VPN wg0 at 10.0.0.2 is down"]]],
      ],
      "labels": [["name": "Family", "count": 1]], "trackers": [["host": "tracker.example.org", "count": 1]],
    ]
  }

  static let secrets = ["Anna", "Holiday", "/srv", "tracker.example.org", "203.0.113.9", "Family", "Secret", "wg0", "10.0.0.2", "DROP", "Movie"]

  @Test("Speeds, totals, peers, DHT and states, and nothing that names anyone or anything")
  func noNames() {
    var numbers = EngineNumbers()
    numbers.take(update: Self.update)
    numbers.take(web: ["downloads": [["id": "w", "name": "Movie.iso", "url": "https://anna:pw@example.com/Movie.iso", "state": "downloading"]]])
    numbers.take(media: ["items": [["id": "m", "title": "Anna sings", "state": "converting"]]])
    numbers.take(uploads: ["items": [["id": "u", "name": "Holiday.mp4", "problem": "Anna's bucket is full"]]])
    numbers.take(memoryUsage: [
      "limit": 200 << 20, "ceiling": 512 << 20, "reserved": 10 << 20, "peak": 20 << 20, "promised": 0, "waiting": 1, "pressure": "warning",
      "byUse": ["pieces": 5 << 20, "Anna's secret use": 1], "holders": [["name": "Anna's Holiday 2026", "reserved": 1]],
    ])
    numbers.count(event: "failed")
    numbers.count(event: "problem")
    numbers.count(event: "completed")
    numbers.count(callError: "notFound")
    numbers.count(callError: "notFound(\"Secret.Project.mkv\")")
    let server = ServerNumbers(
      version: "0.31", uptime: 3600, resident: 30 << 20, users: [.init(number: 1, isRunning: true, restarts: 0, engine: numbers)], streams: 1,
      conversions: 0, wrongSecrets: 2)
    let text = MetricsText.render(server)
    for secret in Self.secrets { #expect(!text.contains(secret), "\(secret) is in the numbers") }
    #expect(text.contains("swirl_download_bytes_per_second{user=\"1\"} 1234.5\n"))
    #expect(text.contains("swirl_downloaded_bytes_total{user=\"1\"} 5000000000\n"))
    #expect(text.contains("swirl_peers{user=\"1\"} 40\n"))
    #expect(text.contains("swirl_dht_nodes{family=\"ipv4\",user=\"1\"} 300\n"))
    #expect(text.contains("swirl_transfers{kind=\"torrent\",state=\"downloading\",user=\"1\"} 1\n"))
    #expect(text.contains("swirl_transfers{kind=\"torrent\",state=\"other\",user=\"1\"} 1\n"))
    #expect(text.contains("swirl_transfers{kind=\"upload\",state=\"failing\",user=\"1\"} 1\n"))
    #expect(text.contains("swirl_memory_bytes{part=\"limit\",user=\"1\"} 209715200\n"))
    #expect(text.contains("swirl_memory_pressure{level=\"warning\",user=\"1\"} 1\n"))
    #expect(text.contains("swirl_errors_total{kind=\"torrent\",user=\"1\"} 1\n"))
    #expect(text.contains("swirl_call_errors_total{code=\"other\",user=\"1\"} 1\n"))
    #expect(text.contains("swirl_build_info{version=\"0.31\"} 1\n"))
    // Every value of every label is one of Swirl's own words or a number.
    for line in text.split(separator: "\n") where !line.hasPrefix("#") {
      for label in line.matches(of: /="([^"]*)"/) {
        #expect(label.output.1.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == ".") }, "\(line)")
      }
    }
  }

  @Test("Every metric has its help and its type, and samples follow them")
  func format() {
    let text = MetricsText.render(ServerNumbers(version: "dev\"\n", uptime: 1, resident: 0, users: [], streams: 0, conversions: 0, wrongSecrets: 0))
    let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
    #expect(lines.last == "")
    var typed: Set<Substring> = []
    for line in lines where line.hasPrefix("# TYPE ") { typed.insert(line.split(separator: " ")[2]) }
    for line in lines where !line.isEmpty && !line.hasPrefix("#") {
      let name = line.prefix { $0 != "{" && $0 != " " }
      #expect(typed.contains(name), "\(line)")
    }
    #expect(text.contains("swirl_build_info{version=\"dev\"} 1"))
  }

  @Test("Labels are Swirl's own words, or other")
  func labels() {
    #expect(MetricsText.label("queuedForDownload") == "queuedForDownload")
    #expect(MetricsText.label("") == "other")
    #expect(MetricsText.label("9lives") == "other")
    #expect(MetricsText.label("two words") == "other")
    #expect(MetricsText.label("ünïcode") == "other")
    #expect(MetricsText.label(String(repeating: "a", count: 41)) == "other")
  }

  @Test("Codes of failed calls don't grow without end")
  func manyCodes() {
    var numbers = EngineNumbers()
    for index in 0..<100 { numbers.count(callError: "code\(index)") }
    #expect(numbers.callErrors.count == EngineNumbers.distinctKinds + 1)
    #expect(numbers.callErrors["other"] == 100 - EngineNumbers.distinctKinds)
  }
}

@Suite("Stopping in time")
struct StopPlanTests {
  @Test("Everyone is asked at once; who's left gets SIGTERM, then SIGKILL, all within the time")
  func steps() {
    var plan = StopPlan(engines: [1, 2, 3], started: 100, within: 8)
    #expect(plan.steps(at: 100) == [.ask([1, 2, 3])])
    #expect(plan.steps(at: 101).isEmpty)
    plan.stopped(1)
    #expect(plan.steps(at: 105.9).isEmpty)
    #expect(plan.steps(at: 106) == [.terminate([2, 3])])
    plan.stopped(2)
    #expect(plan.steps(at: 107.4).isEmpty)
    #expect(plan.steps(at: 107.5) == [.kill([3])])
    #expect(plan.steps(at: 200).isEmpty)
    #expect(plan.killAt <= 100 + 8)
    plan.stopped(3)
    #expect(plan.isDone)
    #expect(plan.nextCheck(after: 108) == nil)
  }

  @Test("Engines that stop in time are never ended")
  func clean() {
    var plan = StopPlan(engines: [1, 2], started: 0, within: 8)
    #expect(plan.steps(at: 0) == [.ask([1, 2])])
    plan.stopped(2)
    plan.stopped(1)
    #expect(plan.isDone)
    #expect(plan.steps(at: 7.9).isEmpty)
  }

  @Test("A second signal ends what's left at once")
  func hurry() {
    var plan = StopPlan(engines: [4], started: 0, within: 30)
    _ = plan.steps(at: 0)
    #expect(plan.hurry() == [.kill([4])])
    #expect(plan.steps(at: 29).isEmpty)
  }

  @Test("Short times still keep their order, and nothing comes before it's due")
  func short() {
    var plan = StopPlan(engines: [1], started: 0, within: 2)
    #expect(plan.terminateAt == 1)
    #expect(plan.killAt == 1.5)
    #expect(plan.nextCheck(after: 0) == 1)
    _ = plan.steps(at: 0)
    #expect(plan.steps(at: 1) == [.terminate([1])])
    #expect(plan.nextCheck(after: 1) == 1.5)
    let empty = StopPlan(engines: [], started: 0, within: 8)
    #expect(empty.isDone)
  }
}

@Suite("Key files")
struct KeyFileTests {
  let me: UInt32 = 1000
  func facts(_ mode: UInt32, owner: UInt32 = 1000, group: UInt32 = 1000, size: Int = 32, regular: Bool = true) -> KeyFileFacts {
    KeyFileFacts(isRegular: regular, mode: mode, owner: owner, group: group, size: size)
  }

  @Test("Only the owner may read it, or root's file for this program's group")
  func rules() {
    #expect(KeyFile.problem(facts(0o600), user: me, groups: [1000]) == nil)
    #expect(KeyFile.problem(facts(0o400), user: me, groups: [1000]) == nil)
    #expect(KeyFile.problem(facts(0o644), user: me, groups: [1000]) == .open(mode: 0o644))
    #expect(KeyFile.problem(facts(0o604), user: me, groups: [1000]) == .open(mode: 0o604))
    #expect(KeyFile.problem(facts(0o620), user: me, groups: [1000]) == .open(mode: 0o620))
    #expect(KeyFile.problem(facts(0o640), user: me, groups: [1000]) == .group(mode: 0o640))
    #expect(KeyFile.problem(facts(0o440, owner: 0, group: 1000), user: me, groups: [1000]) == nil)
    #expect(KeyFile.problem(facts(0o440, owner: 0, group: 5), user: me, groups: [1000]) == .group(mode: 0o440))
    #expect(KeyFile.problem(facts(0o600, owner: 1001), user: me, groups: [1000]) == .owner(1001))
    #expect(KeyFile.problem(facts(0o600, regular: false), user: me, groups: [1000]) == .notAFile)
    #expect(KeyFile.problem(facts(0o600, size: 31), user: me, groups: [1000]) == .short(31))
    #expect(KeyFile.problem(facts(0o600, size: 5000), user: me, groups: [1000]) == .long(5000))
  }

  @Test("Real files: made right, refused when open to others, empty, or a folder")
  func files() throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: "swirl-keys-\(UUID().uuidString)").path
    defer { try? FileManager.default.removeItem(atPath: folder) }
    let made = folder + "/keys/vault.key"
    try KeyFile.make(made)
    #expect(try KeyFile.read(made).count == 32)
    #expect(throws: (any Error).self) { try KeyFile.make(made) }
    let attributes = try FileManager.default.attributesOfItem(atPath: made)
    #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
    chmod(made, 0o644)
    #expect(throws: KeyFileProblem.open(mode: 0o644)) { try KeyFile.read(made) }
    let empty = folder + "/empty"
    #expect(FileManager.default.createFile(atPath: empty, contents: Data(), attributes: [.posixPermissions: 0o600]))
    #expect(throws: KeyFileProblem.short(0)) { try KeyFile.read(empty) }
    #expect(throws: KeyFileProblem.notAFile) { try KeyFile.read(folder + "/keys") }
    #expect(throws: KeyFileProblem.missing) { try KeyFile.read(folder + "/none") }
    // A link is followed, as Kubernetes's secrets are links, and the file it leads to is what's checked.
    chmod(made, 0o600)
    symlink(made, folder + "/link")
    #expect(try KeyFile.read(folder + "/link").count == 32)
  }
}

@Suite("Between the processes, and at the addresses")
struct WireTests {
  @Test("Messages arrive whole, also a byte at a time, and too large ones are refused")
  func frames() throws {
    let one = Frame.message("call", ["id": 1, "method": "torrent.pause"])
    let two = Frame.message("answer", ["id": 1], raw: "answer", Data(#"{"ok":null}"#.utf8))
    var reader = FrameReader()
    for byte in one + two {
      reader.append(Data([byte]))
    }
    let first = try #require(try reader.next())
    let second = try #require(try reader.next())
    #expect(try reader.next() == nil)
    let decoded = try JSONSerialization.jsonObject(with: second) as? [String: Any]
    #expect(decoded?["type"] as? String == "answer")
    #expect((decoded?["answer"] as? [String: Any])?.keys.contains("ok") == true)
    #expect((try JSONSerialization.jsonObject(with: first) as? [String: Any])?["method"] as? String == "torrent.pause")
    var large = FrameReader()
    large.append(Data([0x7F, 0xFF, 0xFF, 0xFF]))
    #expect(throws: FrameError.self) { try large.next() }
    let empty = Frame.message("ready", [:], raw: "value", Data("1".utf8))
    #expect(String(decoding: empty.dropFirst(4), as: UTF8.self).contains("\"value\":1"))
  }

  @Test("Requests' heads, with limits, and what isn't HTTP is refused")
  func heads() throws {
    let request = Array("GET /play/abc/film.mkv?convert=720p&start=12.5 HTTP/1.1\r\nHost: nas\r\nRange: bytes=0-\r\nX-A: 1\r\nx-a: 2\r\n\r\nbody".utf8)
    let (head, length) = try #require(try HTTPRequestHead.parse(request))
    #expect(head.method == "GET")
    #expect(head.path == "/play/abc/film.mkv")
    #expect(head.query == ["convert": "720p", "start": "12.5"])
    #expect(head.headers["range"] == "bytes=0-")
    #expect(head.headers["x-a"] == "1, 2")
    #expect(length == request.count - 4)
    #expect(try HTTPRequestHead.parse(Array("GET / HTTP/1.1\r\nHost: x\r\n".utf8)) == nil)
    let bad = [
      "GET / HTTP/1.1\r\nHost : x\r\n\r\n", "GET / HTTP/1.1\r\n folded\r\n\r\n", "GET  / HTTP/1.1\r\n\r\n", "get / HTTP/1.1\r\n\r\n",
      "GET relative HTTP/1.1\r\n\r\n", "GET /\u{0000} HTTP/1.1\r\n\r\n", "GET / HTTP/1.1\r\nA: b\u{0001}\r\n\r\n", "GET /é HTTP/1.1\r\n\r\n",
    ]
    for text in bad { #expect(throws: HTTPRequestHead.Problem.self, "\(text)") { try HTTPRequestHead.parse(Array(text.utf8)) } }
    #expect(throws: HTTPRequestHead.Problem.version) { try HTTPRequestHead.parse(Array("GET / HTTP/2\r\n\r\n".utf8)) }
    #expect(throws: HTTPRequestHead.Problem.tooLarge) { try HTTPRequestHead.parse(Array(repeating: UInt8(ascii: "a"), count: HTTPRequestHead.maximumSize)) }
    var random = SplitMix(state: 7)
    for _ in 0..<2_000 {
      let bytes = (0..<Int.random(in: 0..<300, using: &random)).map { _ in UInt8.random(in: 0...255, using: &random) }
      _ = try? HTTPRequestHead.parse(bytes + Array("\r\n\r\n".utf8))
    }
  }

  @Test("A secret plays one file for a while, and guessing waits")
  func links() {
    var links = PlayLinks()
    let secret = links.make(user: 1, target: "http://127.0.0.1:4000/t/a/0/film.mkv", now: 0)
    #expect(secret.count == 43)
    #expect(links.make(user: 1, target: "http://127.0.0.1:4000/t/a/0/film.mkv", now: 10) == secret)
    #expect(links.make(user: 2, target: "http://127.0.0.1:4000/t/a/0/film.mkv", now: 10) != secret)
    #expect(links.open(secret, now: 100)?.user == 1)
    #expect(links.open(String(repeating: "A", count: 43), now: 100) == nil)
    #expect(links.open(secret, now: 100 + PlayLinks.idle) == nil)
    let old = links.make(user: 3, target: "http://127.0.0.1:1/x", now: 0)
    for hour in 1...30 { _ = links.open(old, now: Double(hour) * 3000) }
    #expect(links.open(old, now: PlayLinks.longest + 1) == nil)
    links.forget(user: 2)
    var guesses = GuessLimit()
    for second in 0..<19 { guesses.wrong("198.51.100.7", now: Double(second)) }
    #expect(!guesses.isBlocked("198.51.100.7", now: 19))
    guesses.wrong("198.51.100.7", now: 19)
    #expect(guesses.isBlocked("198.51.100.7", now: 20))
    #expect(!guesses.isBlocked("198.51.100.8", now: 20))
    #expect(!guesses.isBlocked("198.51.100.7", now: 20 + GuessLimit.pause))
    #expect(guesses.total == 20)
  }
}

@Suite("Space and memory")
struct SpaceTests {
  @Test("Full at the limit, free again only a little below it")
  func rule() {
    var rule = SpaceRule(limit: 100 << 30)
    #expect(rule.update(used: 99 << 30) == nil)
    #expect(rule.allows(adding: 2 << 30, used: 99 << 30) == false)
    #expect(rule.allows(adding: nil, used: 99 << 30))
    #expect(rule.update(used: 100 << 30) == .full)
    #expect(!rule.allows(adding: nil, used: 50))
    #expect(rule.update(used: (100 << 30) - 1) == nil)
    #expect(rule.update(used: 90 << 30) == .free)
    #expect(spaceInterval(lastMeasureTook: 0.1) == 60)
    #expect(spaceInterval(lastMeasureTook: 100) == 900)
  }

  @Test("Folders are counted once, with what's inside, and links aren't followed")
  func measure() throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: "swirl-space-\(UUID().uuidString)").path
    defer { try? FileManager.default.removeItem(atPath: folder) }
    try FileManager.default.createDirectory(atPath: folder + "/a/b", withIntermediateDirectories: true)
    try Data(repeating: 1, count: 1 << 20).write(to: URL(filePath: folder + "/a/b/file"))
    symlink("/", folder + "/a/root")
    link(folder + "/a/b/file", folder + "/a/hard")
    let once = FolderSpace.measure([folder])
    #expect(once.isComplete)
    // What a file system allocates differs a little, and some compress.
    #expect(once.bytes > 0 && once.bytes < 3 << 20)
    let twice = FolderSpace.measure([folder, folder + "/a"])
    #expect(twice.bytes == once.bytes)
    #expect(!FolderSpace.measure([folder], limit: 1).isComplete)
  }

  @Test("Memory pressure from the service's limit and from waiting, and back only after a while")
  func pressure() {
    var rule = MemoryPressureRule()
    #expect(rule.update(used: 500, limit: 1000, some: 0, full: 0, now: 0) == nil)
    #expect(rule.update(used: 900, limit: 1000, some: 0, full: 0, now: 5) == .warning)
    #expect(rule.update(used: 960, limit: 1000, some: 0, full: 0, now: 10) == .critical)
    #expect(rule.update(used: 100, limit: nil, some: 0, full: 0, now: 15) == nil)
    #expect(rule.update(used: 100, limit: nil, some: 0, full: 0, now: 44) == nil)
    #expect(rule.update(used: 100, limit: nil, some: 0, full: 0, now: 46) == .normal)
    #expect(rule.update(used: nil, limit: nil, some: 25, full: 0, now: 50) == .warning)
    #expect(rule.update(used: nil, limit: nil, some: 0, full: 12, now: 55) == .critical)
    let averages = MemoryPressureRule.averages("some avg10=1.50 avg60=0.10 avg300=0.00 total=1\nfull avg10=0.25 avg60=0 avg300=0 total=0\n")
    #expect(averages.some == 1.5)
    #expect(averages.full == 0.25)
    #expect(MemoryPressureRule.cgroupFolder("0::/system.slice/swirl.service\n") == "/sys/fs/cgroup/system.slice/swirl.service")
    #expect(MemoryPressureRule.cgroupFolder("0::/\n") == "/sys/fs/cgroup")
    #expect(MemoryPressureRule.cgroupFolder("0::/../../etc\n") == nil)
    #expect(MemoryPressureRule.cgroupFolder("12:memory:/x\n") == nil)
  }

  @Test("Log lines for the journal and for a terminal never break in two")
  func logLines() {
    #expect(LogLine.format(priority: 5, level: "notice", tag: "Swirl.Server", text: "a\nb", user: 2, forJournal: true) == "<5>Swirl.Server user 2: a b\n")
    #expect(LogLine.format(priority: 3, level: "error", tag: "Swirl.Server", text: "x\r", user: nil, forJournal: false) == "error Swirl.Server: x \n")
  }
}
