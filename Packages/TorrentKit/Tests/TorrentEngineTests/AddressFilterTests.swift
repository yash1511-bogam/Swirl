import Foundation
import NetworkRoute
import Testing
@testable import TorrentEngine

/// Blocklists come from strangers: whatever they hold is read within limits, and a damaged one changes nothing. Lookups are a
/// binary search in a mapped table, and bans hold for every transfer until they end.
@Suite("Blocklists and bans")
struct AddressFilterTests {
  let root = FileManager.default.temporaryDirectory.appending(path: "SwirlBlocklists-\(UUID().uuidString)", directoryHint: .isDirectory)

  func file(_ name: String, _ data: Data) throws -> URL {
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let url = root.appending(path: name)
    try data.write(to: url)
    return url
  }

  func read(_ text: String) throws -> BlocklistReading { try BlocklistParser.read(fileAt: try file("\(UUID().uuidString).txt", Data(text.utf8))) }

  func key(_ text: String) -> AddressKey { AddressKey(text)! }

  func merged(_ reading: BlocklistReading) -> AddressRanges {
    var ranges = reading.ranges
    ranges.merge()
    return ranges
  }

  static func peer(_ host: String, _ traffic: NetworkRequest.Traffic = .peer, _ direction: NetworkRequest.Direction = .outgoing) -> NetworkRequest {
    NetworkRequest(traffic: traffic, direction: direction, transport: .tcp, target: .address(PeerAddress(host: host, port: 6881)), isPrivate: nil)
  }

  static func isRefused(_ decision: NetworkDecision) -> Bool {
    if case .refused = decision { return true }
    return false
  }

  static func isWaiting(_ decision: NetworkDecision) -> Bool {
    if case .wait = decision { return true }
    return false
  }

  // MARK: Addresses

  @Test func readsAddressesInEveryWay() {
    #expect(AddressKey("1.2.3.4") == .v4(0x0102_0304))
    #expect(AddressKey("001.002.003.004") == .v4(0x0102_0304))
    #expect(AddressKey("::ffff:1.2.3.4") == .v4(0x0102_0304))
    #expect(AddressKey("::") == .v6(0))
    #expect(AddressKey("::1") == .v6(1))
    #expect(AddressKey("2001:db8::1") == .v6(UInt128(0x2001_0DB8) << 96 | 1))
    #expect(AddressKey("[2001:db8::1]") == AddressKey("2001:db8::1"))
    #expect(AddressKey("fe80::1%en0") == AddressKey("fe80::1"))
    #expect(AddressKey("1:2:3:4:5:6:7:8") == .v6(UInt128(0x0001_0002_0003_0004) << 64 | UInt128(0x0005_0006_0007_0008)))
    #expect(AddressKey("1:2:3:4:5:6:7::") == .v6(UInt128(0x0001_0002_0003_0004) << 64 | UInt128(0x0005_0006_0007_0000)))
    #expect(AddressKey("2001:db8::1")?.description == "2001:db8::1")
    #expect(AddressKey("10.0.0.1")?.description == "10.0.0.1")
  }

  @Test(arguments: [
    "", "1.2.3", "1.2.3.4.5", "256.1.1.1", "1.2.3.4.", ".1.2.3", "1..2.3", "1234.1.1.1", "a.b.c.d", ":::", "1:::2", "1::2::3", ":1", "1:", "12345::",
    "1:2:3:4:5:6:7:8:9", "1:2:3:4:5:6:7", "g::1", "::1.2.3", "1.2.3.4::", "::ffff:1.2.3.4:5", "example.com", String(repeating: "1", count: 100),
  ])
  func refusesWhatIsNoAddress(_ text: String) {
    #expect(AddressKey(text) == nil)
  }

  @Test func knowsWhichAddressesNoListNames() {
    #expect(key("127.0.0.1").isExemptFromLists)
    #expect(key("192.168.1.20").isExemptFromLists)
    #expect(key("10.1.2.3").isExemptFromLists)
    #expect(key("172.20.0.1").isExemptFromLists)
    #expect(key("fd12::1").isExemptFromLists)
    #expect(key("fe80::1").isExemptFromLists)
    #expect(key("192.0.2.1").isExemptFromLists)
    #expect(!key("172.32.0.1").isExemptFromLists)
    #expect(!key("8.8.8.8").isExemptFromLists)
    #expect(!key("2a00::1").isExemptFromLists)
    #expect(key("100.64.0.1").isCarrierShared)
    #expect(key("100.127.255.255").isCarrierShared)
    #expect(!key("100.128.0.1").isCarrierShared)
  }

  // MARK: Reading lists

  @Test func readsTheUsualForms() throws {
    let reading = try read(
      """
      # PeerGuardian
      Some name:1.2.3.0-1.2.3.255
      A name: with colons, and commas:5.6.7.0-5.6.7.10
      001.002.004.000 - 001.002.004.255 , 000 , An eMule entry
      009.009.009.000 - 009.009.009.255 , 200 , Allowed by its level
      10.20.30.0/24
      2001:db8:1::/48
      2a01::1-2a01::ff
      v6 name:2a02::-2a02::ffff
      203.0.114.7
      ; a comment
      // another
      8.8.4.0/24 # with a comment behind
      """)
    #expect(reading.entries == 9)
    #expect(reading.leftOut == 1)
    #expect(reading.unreadable == 0)
    let ranges = merged(reading)
    #expect(ranges.ipv4.contains(AddressRanges.Four(start: 0x0102_0300, end: 0x0102_04FF)))
    #expect(ranges.ipv4.contains(AddressRanges.Four(start: 0x0506_0700, end: 0x0506_070A)))
    #expect(ranges.ipv4.contains(AddressRanges.Four(start: 0x0A14_1E00, end: 0x0A14_1EFF)))
    #expect(ranges.ipv4.contains(AddressRanges.Four(start: 0xCB00_7207, end: 0xCB00_7207)))
    #expect(!ranges.ipv4.contains { $0.start <= 0x0909_0901 && $0.end >= 0x0909_0901 })
    #expect(ranges.ipv6.count == 3)
  }

  @Test func readsWindowsAndOldMacLineEndsAndAByteOrderMark() throws {
    let reading = try BlocklistParser.read(fileAt: try file("ends.txt", Data([0xEF, 0xBB, 0xBF]) + Data("a:1.1.1.1-1.1.1.2\r\nb:2.2.2.2-2.2.2.3\r3.3.3.3\n".utf8)))
    #expect(reading.entries == 3)
    #expect(reading.unreadable == 0)
  }

  @Test func mergesWhatTouchesOrOverlaps() throws {
    let reading = try read("1.0.0.0-1.0.0.10\n1.0.0.5-1.0.0.20\n1.0.0.21-1.0.0.30\n1.0.0.40-1.0.0.50\n255.255.255.0-255.255.255.255\n255.255.255.255\n")
    let ranges = merged(reading)
    #expect(ranges.ipv4 == [
      AddressRanges.Four(start: 0x0100_0000, end: 0x0100_001E), AddressRanges.Four(start: 0x0100_0028, end: 0x0100_0032),
      AddressRanges.Four(start: 0xFFFF_FF00, end: 0xFFFF_FFFF),
    ])
  }

  @Test func leavesOutWhatWouldCutOffMostOfTheInternet() throws {
    let reading = try read("0.0.0.0-255.255.255.255\n0.0.0.0/0\n::/0\n11.0.0.0/8\n2001::/16\n")
    #expect(reading.leftOut == 3)
    #expect(reading.entries == 2)
  }

  @Test func readsPackedLists() throws {
    let text = Data("x:1.2.3.0-1.2.3.255\n4.5.6.7\n".utf8)
    #expect(try BlocklistParser.read(fileAt: try file("list.gz", ArchiveMaker.gzip(text))).entries == 2)
    let zip = ArchiveMaker.zip([ArchiveMaker.ZipFile("readme.txt", Data("Hello".utf8)), ArchiveMaker.ZipFile("level1.p2p", text)])
    #expect(try BlocklistParser.read(fileAt: try file("list.zip", zip)).entries == 2)
  }

  // MARK: Hostile lists

  @Test func damagedPackingIsRefused() throws {
    let text = Data("x:1.2.3.0-1.2.3.255\n".utf8)
    let wrongCRC = ArchiveMaker.gzip(text, crc: 0x1234_5678)
    #expect(throws: BlocklistProblem.damagedPacking) { try BlocklistParser.read(fileAt: try file("crc.gz", wrongCRC)) }
    let gzip = ArchiveMaker.gzip(text)
    #expect(throws: BlocklistProblem.damagedPacking) { try BlocklistParser.read(fileAt: try file("cut.gz", gzip.prefix(gzip.count - 6))) }
    var entry = ArchiveMaker.ZipFile("list.txt", text)
    entry.crc = 1
    #expect(throws: BlocklistProblem.damagedPacking) { try BlocklistParser.read(fileAt: try file("crc.zip", ArchiveMaker.zip([entry]))) }
    let sevenZip = Data([0x37, 0x7A, 0xBC, 0xAF, 0x27, 0x1C, 0, 4]) + text
    #expect(throws: BlocklistProblem.unsupportedPacking) { try BlocklistParser.read(fileAt: try file("list.7z", sevenZip)) }
  }

  @Test func whatIsNoListIsRefused() throws {
    #expect(throws: BlocklistProblem.noAddresses) { try read("") }
    #expect(throws: BlocklistProblem.noAddresses) { try read("<html><body>Not found</body></html>\n") }
    #expect(throws: BlocklistProblem.mostlyUnreadable) { try read("1.2.3.4\nnonsense\nmore nonsense\n") }
    #expect(throws: BlocklistProblem.missingFile) { try BlocklistParser.read(fileAt: root.appending(path: "missing.txt")) }
  }

  @Test func randomBytesNeverCrash() throws {
    var generator = SeededBytes(seed: 7)
    for round in 0..<200 {
      let data = Data((0..<(round * 37 % 4096 + 1)).map { _ in generator.next() })
      let reading = try? BlocklistParser.read(fileAt: try file("random-\(round).bin", data))
      // Whatever was found lies within what the bytes could say.
      if let reading { #expect(reading.entries <= data.count) }
    }
  }

  @Test func hostileLinesStayWithinLimits() throws {
    let long = String(repeating: "x", count: 100_000) + ":1.2.3.4-1.2.3.5"
    let colons = String(repeating: ":", count: 900) + "1.2.3.4"
    // The long line can't be read; the one with the colons is a name of colons before its address.
    let reading = try read(
      "\(long)\n\(colons)\n5.5.5.5\n6.6.6.6\n2.2.2.2-1.1.1.1\n1.1.1.1-::1\n7.7.7.7/33\n::ffff:1.2.3.0/90\n8.8.8.8\n9.9.9.9\n4.4.4.4/32\n")
    #expect(reading.entries == 6)
    #expect(reading.unreadable == 5)
    #expect(merged(reading).ipv4.count == 6)
  }

  // MARK: Tables

  @Test func aMillionRangesCompileIntoATableThatIsSearchedNotScanned() throws {
    var text = Data()
    text.reserveCapacity(30 << 20)
    for index in 0..<1_000_000 {
      let start = UInt32(index) << 12
      let first = "\(start >> 24).\(start >> 16 & 0xFF).\(start >> 8 & 0xFF)"
      text.append(contentsOf: "n\(index):\(first).0-\(first).255\n".utf8)
    }
    var reading = try BlocklistParser.read(fileAt: try file("million.p2p", text))
    #expect(reading.entries == 1_000_000)
    reading.ranges.merge()
    #expect(reading.ranges.ipv4.count == 1_000_000)
    let url = root.appending(path: "million.table")
    try AddressTable.write(reading.ranges, entries: reading.entries, to: url)
    // Eight bytes a range and the header: nothing else is kept.
    #expect((try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.intValue == 64 + 8 * 1_000_000)
    let table = try AddressTable.open(url)
    #expect(table.ipv4Count == 1_000_000)
    for index in [0, 1, 4_095, 500_000, 999_999] {
      let start = UInt32(index) << 12
      for (value, expected) in [(start, true), (start + 255, true), (start + 256, false), (start + 4_095, false)] {
        var probes = 0
        #expect(table.contains(.v4(value), probes: &probes) == expected)
        // A binary search: at most the bits of the count, plus one.
        #expect(probes <= 21)
      }
    }
  }

  @Test func aDamagedTableIsNeverUsed() throws {
    var ranges = try read("1.2.3.0/24\n2001:db8::/32\n").ranges
    ranges.merge()
    let url = root.appending(path: "list.table")
    try AddressTable.write(ranges, entries: 2, to: url)
    let table = try AddressTable.open(url)
    #expect(table.contains(key("1.2.3.99")))
    #expect(table.contains(key("2001:db8::abcd")))
    #expect(!table.contains(key("1.2.4.0")))
    var data = try Data(contentsOf: url)
    data[data.count - 3] ^= 0x40
    try data.write(to: url)
    #expect(throws: AddressTable.Problem.damaged) { try AddressTable.open(url) }
    try data.prefix(data.count - 8).write(to: url)
    #expect(throws: AddressTable.Problem.damaged) { try AddressTable.open(url) }
    try Data("SWBL".utf8).write(to: url)
    #expect(throws: AddressTable.Problem.damaged) { try AddressTable.open(url) }
  }

  // MARK: The filter

  /// Offline, so that no list from the web is ever loaded by itself.
  func environment() -> AddressFilter.Environment {
    var offline = NetworkState()
    offline.isAvailable = false
    let network = offline
    return AddressFilter.Environment(
      database: ResumeDatabase(url: root.appending(path: "Library.sqlite")), router: { NetworkRouter(rules: RouteRules(), watchesNetworks: false) },
      network: { network })
  }

  /// A filter with one imported list on.
  func makeFilter(with list: String, appliesToServers: Bool = false) async throws -> (AddressFilter, UUID) {
    let id = UUID()
    let filter = AddressFilter(folder: root.appending(path: "Lists", directoryHint: .isDirectory))
    await filter.start(environment())
    do {
      _ = try await filter.importList(id, from: try file("import-\(id.uuidString).txt", Data(list.utf8)))
    } catch {
      await filter.stop()
      throw error
    }
    filter.apply(BlocklistSettings(lists: [BlocklistSource(id: id, name: "Test")], appliesToServers: appliesToServers))
    await filter.settled()
    return (filter, id)
  }

  @Test func keepsListedAddressesAwayBothWaysAndFromTheDHT() async throws {
    let (filter, _) = try await makeFilter(with: "x:8.8.8.0-8.8.8.255\n192.168.0.0/16\n2a00:1450::/32\n")
    defer { Task { await filter.stop() } }
    #expect(Self.isRefused(filter.decide(Self.peer("8.8.8.8"))))
    #expect(Self.isRefused(filter.decide(Self.peer("8.8.8.8", .peer, .incoming))))
    #expect(Self.isRefused(filter.decide(Self.peer("8.8.8.8", .dht))))
    #expect(Self.isRefused(filter.decide(Self.peer("2a00:1450::5"))))
    #expect(!Self.isRefused(filter.decide(Self.peer("8.8.9.1"))))
    // The home network and this device are never on a list, and trackers only when asked for.
    #expect(!Self.isRefused(filter.decide(Self.peer("192.168.1.5"))))
    #expect(!Self.isRefused(filter.decide(Self.peer("127.0.0.1"))))
    #expect(!Self.isRefused(filter.decide(Self.peer("8.8.8.8", .tracker))))
    #expect(!Self.isRefused(filter.decide(Self.peer("8.8.8.8", .localDiscovery))))
    #expect(filter.blocks(PeerAddress(host: "8.8.8.8", port: 1)))
    #expect(filter.status.ipv4Ranges == 2)
  }

  @Test func appliesToTrackersWhenAskedTo() async throws {
    let (filter, _) = try await makeFilter(with: "8.8.8.0/24\n", appliesToServers: true)
    defer { Task { await filter.stop() } }
    #expect(Self.isRefused(filter.decide(Self.peer("8.8.8.8", .tracker))))
    #expect(await filter.refusal(forServer: URL(string: "http://8.8.8.8:6969/announce")!, factory: .standalone) != nil)
    #expect(await filter.refusal(forServer: URL(string: "http://9.9.9.9:6969/announce")!, factory: .standalone) == nil)
  }

  @Test func aDamagedListChangesNothing() async throws {
    let (filter, id) = try await makeFilter(with: "8.8.8.0/24\n")
    defer { Task { await filter.stop() } }
    let before = filter.status.list(id)?.entries
    await #expect(throws: BlocklistProblem.noAddresses) {
      _ = try await filter.importList(id, from: try file("page.html", Data("<html>Service unavailable</html>".utf8)))
    }
    await #expect(throws: BlocklistProblem.mostlyUnreadable) {
      _ = try await filter.importList(id, from: try file("garbage.txt", Data("9.9.9.9\nwhat\nis\nthis\n".utf8)))
    }
    await filter.settled()
    #expect(Self.isRefused(filter.decide(Self.peer("8.8.8.8"))))
    #expect(!Self.isRefused(filter.decide(Self.peer("9.9.9.9"))))
    #expect(filter.status.list(id)?.entries == before)
  }

  @Test func peersWaitUntilTheListsAreReady() async throws {
    let settings = BlocklistSettings(lists: [BlocklistSource(name: "Somewhere", url: URL(string: "https://lists.invalid/level1.gz"))])
    let filter = AddressFilter(folder: root.appending(path: "Waiting", directoryHint: .isDirectory), settings: settings)
    #expect(Self.isWaiting(filter.decide(Self.peer("8.8.8.8"))))
    // What the route asks with, and the home network, never wait.
    #expect(!Self.isWaiting(filter.decide(Self.peer("192.0.2.1"))))
    #expect(!Self.isWaiting(filter.decide(Self.peer("192.168.1.1"))))
    filter.apply(settings)
    await filter.start(environment())
    await filter.settled()
    await filter.stop()
    #expect(!Self.isWaiting(filter.decide(Self.peer("8.8.8.8"))))
  }

  @Test func bansByHandHoldUntilLifted() async {
    let filter = AddressFilter()
    #expect(filter.ban("5.6.7.8", until: nil, context: "A film"))
    #expect(!filter.ban("example.com", until: nil, context: nil))
    #expect(!filter.ban("127.0.0.1", until: nil, context: nil))
    #expect(Self.isRefused(filter.decide(Self.peer("5.6.7.8"))))
    #expect(Self.isRefused(filter.decide(Self.peer("5.6.7.8", .dht))))
    #expect(!Self.isRefused(filter.decide(Self.peer("5.6.7.8", .tracker))))
    #expect(filter.activeBans().map(\.address) == ["5.6.7.8"])
    filter.lift("5.6.7.8")
    #expect(!Self.isRefused(filter.decide(Self.peer("5.6.7.8"))))
    #expect(filter.status.bans == 0)
  }

  @Test func automaticBansEndAndGrowLonger() {
    let filter = AddressFilter()
    let longAgo = Date().addingTimeInterval(-3 * 24 * 3600)
    let first = filter.banAutomatically("5.6.7.8", for: .corruptData, context: nil, now: longAgo)
    #expect(first?.ends == longAgo.addingTimeInterval(24 * 3600))
    // It ended two days ago.
    #expect(!Self.isRefused(filter.decide(Self.peer("5.6.7.8"))))
    #expect(filter.activeBans().isEmpty)
    let second = filter.banAutomatically("5.6.7.8", for: .corruptData, context: nil)
    #expect(second?.strikes == 2)
    #expect(second?.ends == second?.started.addingTimeInterval(2 * 24 * 3600))
    #expect(Self.isRefused(filter.decide(Self.peer("5.6.7.8"))))
    // Forgotten a month after they end.
    filter.sweepBans(now: Date().addingTimeInterval(40 * 24 * 3600))
    #expect(filter.banAutomatically("5.6.7.8", for: .corruptData, context: nil)?.strikes == 1)
  }

  @Test func aSharedAddressIsNeverBannedForLong() {
    let filter = AddressFilter()
    for _ in 0..<3 { filter.saw(Data.random(count: 20), at: "9.8.7.6") }
    let shared = filter.banAutomatically("9.8.7.6", for: .corruptData, context: nil)
    #expect(shared?.isShared == true)
    #expect(shared.map { $0.ends!.timeIntervalSince($0.started) } == BanRules.sharedLongest)
    let carrier = filter.banAutomatically("100.70.1.2", for: .tookWithoutGiving, context: nil)
    #expect(carrier?.isShared == true)
    #expect(carrier.map { $0.ends!.timeIntervalSince($0.started) }! <= BanRules.sharedLongest)
    // One by hand stays as the person made it.
    filter.ban("4.4.4.4", until: nil, context: nil)
    #expect(filter.banAutomatically("4.4.4.4", for: .corruptData, context: nil) == nil)
    #expect(filter.activeBans().first { $0.address == "4.4.4.4" }?.ends == nil)
  }

  @Test func bansAreKeptForTheNextStart() async throws {
    let first = AddressFilter()
    let environment = environment()
    await first.start(environment)
    first.ban("5.6.7.8", until: nil, context: nil)
    first.banAutomatically("6.7.8.9", for: .fakeProgress, context: "A film")
    await first.stop()
    let second = AddressFilter()
    await second.start(environment)
    await second.stop()
    #expect(Set(second.activeBans().map(\.address)) == ["5.6.7.8", "6.7.8.9"])
    #expect(Self.isRefused(second.decide(Self.peer("6.7.8.9"))))
  }

  @Test func oldSettingsStillOpen() throws {
    let settings = try JSONDecoder().decode(BlocklistSettings.self, from: Data(#"{"lists":[{"id":"6B1C3E1E-0F7B-4C55-9C2B-1A1D1C1E1F10"}],"updateHours":5}"#.utf8))
    #expect(settings.lists.count == 1)
    #expect(settings.tidied.updateHours == BlocklistSettings.standardUpdateHours)
    #expect(try JSONDecoder().decode(BlocklistSettings.self, from: Data("{}".utf8)) == BlocklistSettings())
    let sources = BlocklistSettings(lists: [BlocklistSource(name: "x", url: URL(string: "ftp://example.com/list")), BlocklistSource(name: " ")]).tidied
    #expect(sources.lists[0].isEnabled == false)
    #expect(sources.lists[1].name == "Blocklist")
  }
}

/// The same bytes on every run.
struct SeededBytes {
  var state: UInt64

  init(seed: UInt64) { state = seed }

  mutating func next() -> UInt8 {
    state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
    return UInt8(truncatingIfNeeded: state >> 33)
  }
}
