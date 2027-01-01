import Foundation
import Testing
@testable import TorrentEngine

/// The history of what moved, by day, category and tracker: added up in the library, within its limits, exported without
/// letting a tracker's name become a formula, and deleted when the person wants that.
@Suite("History", .serialized, .timeLimit(.minutes(2)))
struct HistoryTests {
  static func database() -> (ResumeDatabase, URL) {
    let root = FileManager.default.temporaryDirectory.appending(path: "SwirlHistory-\(UUID().uuidString)")
    return (ResumeDatabase(url: root.appending(path: "library.sqlite")), root)
  }

  static func entry(_ day: String, _ category: String = "", _ tracker: String = "", down: Int64 = 0, up: Int64 = 0, finished: Int = 0) -> HistoryEntry {
    HistoryEntry(day: day, category: category, tracker: tracker, downloaded: down, uploaded: up, finished: finished)
  }

  @Test func addsUpByDayCategoryAndTracker() async throws {
    let (database, root) = Self.database()
    defer { try? FileManager.default.removeItem(at: root) }
    defer { Task { await database.close() } }
    try await database.addHistory([Self.entry("2026-03-28", "films", "tracker.example.org", down: 100, up: 5), Self.entry("2026-03-29", down: 7)])
    try await database.addHistory([Self.entry("2026-03-28", "films", "tracker.example.org", down: 50, up: 1, finished: 1)])
    let all = try await database.history(since: nil)
    #expect(all == [Self.entry("2026-03-28", "films", "tracker.example.org", down: 150, up: 6, finished: 1), Self.entry("2026-03-29", down: 7)])
    #expect(try await database.history(since: "2026-03-29") == [Self.entry("2026-03-29", down: 7)])
    try await database.deleteHistory()
    #expect(try await database.history(since: nil).isEmpty)
    await database.close()
  }

  @Test func keepsWithinItsLimits() async throws {
    let (database, root) = Self.database()
    defer { try? FileManager.default.removeItem(at: root) }
    defer { Task { await database.close() } }
    // More trackers in a day than it keeps rows for: the rest goes into one row.
    let crowded = (0..<(TransferHistory.rowsPerDay + 20)).map { Self.entry("2026-01-01", "", "tracker\($0).example", down: 1) }
    try await database.addHistory(crowded)
    let day = try await database.history(since: nil)
    #expect(day.count == TransferHistory.rowsPerDay + 1)
    #expect(day.first { $0.tracker == TransferHistory.everythingElse }?.downloaded == 20)
    #expect(day.reduce(0) { $0 + $1.downloaded } == Int64(crowded.count))
    // More days than it keeps: the oldest go.
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "UTC")!
    let first = calendar.date(from: DateComponents(year: 2025, month: 1, day: 1))!
    let days = (0..<(TransferHistory.keptDays + 10)).map { TransferHistory.day(of: first.addingTimeInterval(Double($0) * 86_400), calendar: calendar) }
    try await database.addHistory(days.map { Self.entry($0, up: 1) })
    let kept = Set(try await database.history(since: nil).map(\.day))
    #expect(kept.count == TransferHistory.keptDays)
    #expect(kept.min() == days[10] && kept.max() == days.last)
    await database.close()
  }

  @Test func theRecorderKeepsAFewThousandRowsBetweenSaves() {
    var recorder = HistoryRecorder()
    for index in 0..<(HistoryRecorder.maximumPending + 100) {
      recorder.add(day: "2026-03-29", category: nil, tracker: "t\(index)", downloaded: 1, uploaded: 0, finished: 0)
    }
    recorder.add(day: "2026-03-29", category: "c\u{7}", tracker: String(repeating: "x", count: 1_000), downloaded: .max, uploaded: -5, finished: 1)
    recorder.add(day: "2026-03-29", category: "c\u{7}", tracker: String(repeating: "x", count: 1_000), downloaded: .max, uploaded: 3, finished: 1)
    let entries = recorder.take()
    #expect(entries.count == HistoryRecorder.maximumPending + 1)
    #expect(entries.first { $0.tracker == TransferHistory.everythingElse }?.downloaded == .max)
    #expect(entries.reduce(0) { $0 + ($1.tracker == TransferHistory.everythingElse ? 0 : $1.downloaded) } == Int64(HistoryRecorder.maximumPending))
    #expect(recorder.isEmpty)
    // What couldn't be saved comes back for the next time.
    recorder.restore([Self.entry("2026-03-29", "c", "t", down: 4)])
    recorder.restore([Self.entry("2026-03-29", "c", "t", down: 6)])
    #expect(recorder.take() == [Self.entry("2026-03-29", "c", "t", down: 10)])
  }

  @Test func daysAreTheDevicesOwn() {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "Europe/Berlin")!
    #expect(TransferHistory.day(of: TimePlanTests.utc("2026-03-28T22:59:00Z"), calendar: calendar) == "2026-03-28")
    #expect(TransferHistory.day(of: TimePlanTests.utc("2026-03-28T23:00:00Z"), calendar: calendar) == "2026-03-29")
    // After the clocks went forward, the day still ends at midnight.
    #expect(TransferHistory.day(of: TimePlanTests.utc("2026-03-29T21:59:00Z"), calendar: calendar) == "2026-03-29")
    #expect(TransferHistory.day(of: TimePlanTests.utc("2026-03-29T22:00:00Z"), calendar: calendar) == "2026-03-30")
  }

  @Test func exportsWithoutFormulas() throws {
    let entries = [
      Self.entry("2026-03-29", "films", "=HYPERLINK(\"http://example.org\",\"x\")", down: 1, up: 2, finished: 1), Self.entry("2026-03-29", "", "a,b", up: 3),
      Self.entry("2026-03-30", "gone", "+plus", down: 9), Self.entry("2026-03-30", "", "line\nbreak"),
    ]
    let csv = String(decoding: try TransferHistory.export(entries, as: .csv, names: ["films": "Films, \"new\""]), as: UTF8.self)
    #expect(
      csv == """
        Day,Category,Tracker,Downloaded,Uploaded,Finished\r
        2026-03-29,"Films, ""new""\","'=HYPERLINK(""http://example.org"",""x"")",1,2,1\r
        2026-03-29,,"a,b",0,3,0\r
        2026-03-30,gone,'+plus,9,0,0\r
        2026-03-30,,"line
        break",0,0,0\r

        """)
    let json = try TransferHistory.export(entries, as: .json, names: ["films": "Films"])
    let rows = try #require(try JSONSerialization.jsonObject(with: json) as? [[String: Any]])
    #expect(rows.count == 4 && rows[0]["categoryName"] as? String == "Films" && rows[2]["categoryName"] as? String == "")
    #expect(TransferHistory.cell("@SUM(1)") == "'@SUM(1)" && TransferHistory.cell("-1") == "'-1" && TransferHistory.cell("plain") == "plain")
  }

  /// A real transfer between two sessions on this computer: the history knows what each moved, and that one finished.
  @Test func sessionsRecordWhatMoved() async throws {
    let workspace = LoopbackTransferTests.Workspace()
    defer { workspace.cleanup() }
    let content = try workspace.makeContent()
    var options = TorrentCreator.Options()
    options.pieceLength = 32 * 1024
    let torrent = try TorrentCreator().create(from: content, options: options)
    let seeder = workspace.session("seed", directory: workspace.seedDirectory, encryption: .disabled)
    let leecher = workspace.session("leech", directory: workspace.leechDirectory, encryption: .disabled)
    await seeder.start()
    defer { Task { await seeder.shutdown() } }
    defer { Task { await leecher.shutdown() } }
    await leecher.start()
    let id = try await seeder.add(torrentFile: torrent)
    try await LoopbackTransferTests.waitForCompletion(seeder, id: id)
    _ = try await leecher.add(torrentFile: torrent)
    await leecher.addPeer(id, address: PeerAddress(host: "127.0.0.1", port: await seeder.listeningPort))
    try await LoopbackTransferTests.waitForCompletion(leecher, id: id)
    let size = try #require(await leecher.details(for: id)?.snapshot.wantedSize)
    // The last second of it is noted with one of the next refreshes, however long those take on this machine.
    for _ in 0..<600 {
      let got = await leecher.history().reduce(Int64(0)) { $0 + $1.downloaded }, gave = await seeder.history().reduce(Int64(0)) { $0 + $1.uploaded }
      if got >= size, gave >= size { break }
      try await Task.sleep(for: .milliseconds(100))
    }
    let received = await leecher.history().reduce(Int64(0)) { $0 + $1.downloaded }
    #expect(received >= size)
    #expect(await leecher.history().reduce(0) { $0 + $1.finished } == 1)
    #expect(await seeder.history().reduce(Int64(0)) { $0 + $1.uploaded } >= size)
    let csv = String(decoding: try await leecher.exportHistory(as: .csv), as: UTF8.self)
    #expect(csv.hasPrefix("Day,Category,Tracker,Downloaded,Uploaded,Finished"))
    try await leecher.deleteHistory()
    #expect(await leecher.history().isEmpty)
    await seeder.shutdown()
    await leecher.shutdown()
  }
}
