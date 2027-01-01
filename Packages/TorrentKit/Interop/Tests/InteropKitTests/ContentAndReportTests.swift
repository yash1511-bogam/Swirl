import Foundation
import Testing
import TorrentCore
@testable import InteropKit

@Suite("Datasets and reports")
struct ContentAndReportTests {
  @Test func datasetsHaveAShortLastPiece() {
    for pieceLength in Matrix.pieceLengths {
      let dataset = Dataset.suiting(Cell(client: .qbittorrent, direction: .swirlSends, pieceLength: pieceLength))
      #expect(dataset.size >= Int64(pieceLength) * 5 / 2)
      #expect(dataset.size % Int64(pieceLength) != 0)
    }
    let many = Dataset.suiting(Cell(client: .qbittorrent, direction: .swirlSends, layout: .many))
    let files = many.files
    #expect(files.count == 10_000)
    #expect(Set(files.map(\.path)).count == 10_000)
    #expect(files.contains { $0.size == 0 } && files.contains { $0.size > 200 * 1024 })
    #expect(files.contains { $0.path.contains("ü") })
  }

  @Test func theSameDataEverywhereAndChangesAreFound() throws {
    let root = FileManager.default.temporaryDirectory.appending(path: "InteropContent-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    let dataset = Dataset(layout: .one, size: 300_001)
    let first = try ContentStore(root: root.appending(path: "a")).prepare(dataset)
    let second = try ContentStore(root: root.appending(path: "b")).prepare(dataset)
    #expect(first == second)
    #expect(first.entries.first?.size == 300_001)

    let store = ContentStore(root: root.appending(path: "a"))
    let received = root.appending(path: "received")
    try FileManager.default.createDirectory(at: received, withIntermediateDirectories: true)
    let copy = received.appending(path: dataset.payloadName)
    try FileManager.default.copyItem(at: store.payload(of: dataset), to: copy)
    #expect(ContentStore.compare(first, receivedIn: received).isEmpty)

    var bytes = try Data(contentsOf: copy)
    bytes[150_000] ^= 1
    try bytes.write(to: copy)
    #expect(ContentStore.compare(first, receivedIn: received) == ["\(dataset.payloadName): different content"])
    try bytes.prefix(1_000).write(to: copy)
    #expect(ContentStore.compare(first, receivedIn: received).first?.contains("1000 bytes") == true)
    try FileManager.default.removeItem(at: copy)
    #expect(ContentStore.compare(first, receivedIn: received).first?.hasPrefix("missing") == true)
  }

  @Test func webSeedsLeaveTheHashAlone() throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: "InteropSeeds-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: folder) }
    try FileManager.default.createDirectory(at: folder.appending(path: "Album"), withIntermediateDirectories: true)
    try Data(repeating: 7, count: 70_000).write(to: folder.appending(path: "Album/a.bin"))
    try Data(repeating: 9, count: 1_000).write(to: folder.appending(path: "Album/b.bin"))
    var options = TorrentCreator.Options()
    options.pieceLength = 16 * 1024
    options.trackerTiers = [["http://10.66.0.20:6969/announce"]]
    let torrent = try TorrentCreator().create(from: folder.appending(path: "Album"), options: options)
    let seeded = try Torrents.withWebSeeds(torrent, ["http://10.66.0.26/work/cell/seed/"])
    let before = try Metainfo(data: torrent)
    let after = try Metainfo(data: seeded)
    #expect(after.info.infoHashes == before.info.infoHashes)
    #expect(after.info.rawInfo == before.info.rawInfo)
    #expect(after.webSeeds == ["http://10.66.0.26/work/cell/seed/"])
    #expect(try Metainfo(data: Torrents.withWebSeeds(seeded, [])).webSeeds.isEmpty)
    #expect(throws: (any Error).self) { try Torrents.withWebSeeds(Data("not bencode".utf8), []) }
  }

  func sampleRun() -> RunResult {
    let pass = CellResult(cell: Cell(client: .qbittorrent, direction: .swirlSends), verdict: .passed, seconds: 3)
    let skip = Skip(.notYet, "Swirl has no uTP yet.", item: "uTP")
    let utp = CellResult(cell: Cell(client: .qbittorrent, direction: .swirlReceives, transport: .utp), verdict: .skipped, reason: skip.reason, skip: skip)
    let fail = CellResult(cell: Cell(client: .aria2, direction: .swirlReceives), verdict: .failed, reason: "a | b\nc")
    let caught = CellResult(cell: Cell(client: .qbittorrent, direction: .swirlSends, encryption: .off, corruption: .pieceData), verdict: .caught)
    return RunResult(
      started: Date(timeIntervalSince1970: 1_800_000_000), finished: Date(timeIntervalSince1970: 1_800_000_600), set: .quick,
      placement: .host, swirl: "abc123", sandboxed: true, versions: ["qbittorrent": "qBittorrent v5.3.2", "aria2": "aria2 1.37.0"],
      images: [:], warnings: [], cells: [pass, utp, fail, caught])
  }

  @Test func tablesSayWhatHappened() throws {
    let run = sampleRun()
    #expect(run.failed)
    let table = Report.compatibility(run)
    #expect(table.hasPrefix(Report.begin) && table.hasSuffix(Report.end + "\n"))
    #expect(table.contains("| qBittorrent | qBittorrent v5.3.2 | 1 of 1 pass | – |"))
    #expect(table.contains("| uTP | – | not yet (uTP) |"))
    #expect(table.contains("| corrupt piece-data, encryption off | caught | – |") || table.contains("| encryption off, corrupt piece-data | caught | – |"))
    #expect(table.contains("a \\| b c"))
    #expect(table.contains("Swirl has no uTP yet."))

    let document = "# Title\n\nWritten by people.\n\n\(Report.begin)\nold table\n\(Report.end)\n\nMore by people.\n"
    let replaced = try Report.replaceGenerated(in: document, with: table)
    #expect(replaced.hasPrefix("# Title\n\nWritten by people.\n\n\(Report.begin)"))
    #expect(replaced.hasSuffix("\(Report.end)\n\nMore by people.\n"))
    #expect(!replaced.contains("old table"))
    #expect(throws: InteropError.self) { try Report.replaceGenerated(in: "no marks", with: table) }

    let url = FileManager.default.temporaryDirectory.appending(path: "interop-\(UUID().uuidString).json")
    defer { try? FileManager.default.removeItem(at: url) }
    try run.save(to: url)
    let loaded = try RunResult.load(from: url)
    #expect(loaded.cells == run.cells)
    #expect(loaded.finished == run.finished)
  }

  @Test func partsOfOneRunMakeOneTable() throws {
    let cells = Matrix.cells(.quick)
    let first = try #require(cells.first { $0.client == .qbittorrent })
    let second = try #require(cells.first { $0.client == .aria2 })
    func part(_ cell: Cell, started: TimeInterval, commit: String = "abc") -> RunResult {
      RunResult(
        started: Date(timeIntervalSince1970: started), finished: Date(timeIntervalSince1970: started + 60), set: .quick, placement: .network,
        swirl: commit, sandboxed: false, versions: [cell.client.rawValue: "1"], images: [cell.client.rawValue: "image"], warnings: ["closed"],
        cells: [CellResult(cell: cell, verdict: .passed)])
    }
    // Given the other way around, they come out in the matrix's order.
    let merged = try RunResult.merged([part(second, started: 100), part(first, started: 50)])
    #expect(merged.cells.map(\.id) == [first.id, second.id])
    #expect(merged.versions == ["qbittorrent": "1", "aria2": "1"])
    #expect(merged.warnings == ["closed"])
    #expect(merged.started == Date(timeIntervalSince1970: 50) && merged.finished == Date(timeIntervalSince1970: 160))
    #expect(merged.swirl == "abc")
    let mixed = try RunResult.merged([part(first, started: 0), part(second, started: 0, commit: "def")])
    #expect(mixed.warnings.contains { $0.contains("different commits") })
    var nightly = part(second, started: 0)
    nightly.set = .nightly
    #expect(throws: InteropError.self) { try RunResult.merged([part(first, started: 0), nightly]) }
    #expect(throws: InteropError.self) { try RunResult.merged([]) }
  }
}
