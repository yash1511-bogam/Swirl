import Foundation
import Testing
@testable import InteropKit

@Suite("Matrix")
struct MatrixTests {
  @Test func everyCellHasItsOwnName() {
    for set in TestSet.allCases {
      let cells = Matrix.cells(set)
      #expect(Set(cells.map(\.id)).count == cells.count, "\(set)")
    }
  }

  @Test func quickSetHasBothDirectionsWithEveryClient() {
    let cells = Matrix.cells(.quick)
    for client in ClientKind.allCases {
      for direction in Direction.allCases {
        #expect(cells.contains { $0.client == client && $0.direction == direction && $0.corruption == .none })
      }
    }
    #expect(cells.contains { $0.expectsFailure && $0.direction == .swirlSends })
    #expect(cells.contains { $0.expectsFailure && $0.direction == .swirlReceives })
  }

  @Test func nightlySetHasEveryValueOfEveryDimension() {
    let cells = Matrix.cells(.nightly)
    for client in ClientKind.allCases {
      let mine = cells.filter { $0.client == client }
      #expect(Set(mine.map(\.format)) == Set(TorrentFormat.allCases))
      #expect(Set(mine.map(\.start)) == Set(StartKind.allCases))
      #expect(Set(mine.map(\.encryption)) == Set(Encryption.allCases))
      #expect(Set(mine.map(\.family)) == Set(IPFamily.allCases))
      #expect(Set(mine.map(\.transport)) == Set(Transport.allCases))
      #expect(Set(mine.map(\.discovery)) == Set(Discovery.allCases))
      #expect(Set(mine.map(\.interruption)) == Set(Interruption.allCases))
      #expect(Set(mine.map(\.layout)) == Set(FileLayout.allCases))
      #expect(Set(mine.map(\.line)) == Set(Line.allCases))
      #expect(Set(mine.map(\.corruption)) == Set(Corruption.allCases))
      #expect(Set(mine.map(\.pieceLength)) == Set(Matrix.pieceLengths))
    }
    // Every combination of the core, in both directions.
    let core = cells.filter {
      $0.family == .v4 && $0.transport == .tcp && $0.discovery == .direct && $0.interruption == .none && $0.pieceLength == Matrix.basePieceLength
        && $0.layout == .one && $0.line == .clean && $0.corruption == .none && $0.swirlEncryption == nil && $0.proxy == nil
    }
    #expect(core.count == ClientKind.allCases.count * Direction.allCases.count * 3 * 2 * 3)
  }

  @Test func eachSideHasAnEncryptionModeOfItsOwn() {
    let cells = Matrix.cells(.nightly)
    for client in ClientKind.allCases {
      for direction in Direction.allCases {
        for (swirl, other) in Matrix.mixedEncryption {
          #expect(cells.contains { $0.client == client && $0.direction == direction && $0.encryption == other && $0.swirlEncryption == swirl })
        }
      }
    }
    #expect(Matrix.mixedEncryption.allSatisfy { $0.swirl != $0.other && !($0.swirl == .off && $0.other == .required) })
    #expect(Matrix.cells(.quick).contains { $0.swirlEncryption == .required && $0.encryption == .preferred })
    // Cells with one mode for both keep the names of earlier runs.
    #expect(!Cell(client: .qbittorrent, direction: .swirlSends, encryption: .required).id.contains("swirl-"))
    #expect(Cell(client: .qbittorrent, direction: .swirlSends, swirlEncryption: .off).id.hasSuffix(".swirl-off"))
    #expect(Cell(client: .qbittorrent, direction: .swirlSends, swirlEncryption: .off).variation.contains("Swirl's encryption off"))
  }

  @Test func piecesGoFromSixteenKilobytesToSixtyFourMegabytes() {
    #expect(Matrix.pieceLengths.first == 16 * 1024)
    #expect(Matrix.pieceLengths.last == 64 * 1024 * 1024)
    #expect(Matrix.pieceLengths.allSatisfy { $0 & ($0 - 1) == 0 })
    #expect(Matrix.label(pieceLength: 16 * 1024) == "16k")
    #expect(Matrix.label(pieceLength: 64 << 20) == "64m")
  }

  @Test func deliberateErrorsFitTheirDirectionAndConnection() {
    for cell in Matrix.cells(.nightly) where cell.expectsFailure {
      #expect(cell.corruption.applies(to: cell.direction))
      // The relay can only read messages on a plain connection.
      if cell.corruption.needsPlaintext { #expect(cell.encryption == .off) }
    }
    #expect(!Corruption.pieceData.applies(to: .swirlReceives))
    #expect(!Corruption.request.applies(to: .swirlSends))
  }

  @Test func reasonsAreWrittenDown() {
    let utp = Cell(client: .qbittorrent, direction: .swirlSends, transport: .utp)
    #expect(Capabilities.skip(utp, placement: .network) == nil)
    #expect(Capabilities.skip(utp, placement: .host) == nil)
    let noUTP = Cell(client: .rtorrent, direction: .swirlReceives, transport: .utp)
    #expect(Capabilities.skip(noUTP, placement: .network)?.kind == .unsupported)
    let webSeed = Cell(client: .qbittorrent, direction: .swirlReceives, discovery: .webSeed)
    #expect(Capabilities.skip(webSeed, placement: .network) == nil)
    let dht = Cell(client: .deluge, direction: .swirlReceives, discovery: .dht)
    #expect(Capabilities.skip(dht, placement: .host)?.kind == .placement)
    #expect(Capabilities.skip(dht, placement: .network) == nil)
    // Swirl holepunches inside the network: behind the first router, against qBittorrent's copy behind the second.
    let holepunch = Cell(client: .qbittorrent, direction: .swirlReceives, transport: .utp, discovery: .holepunch)
    #expect(Capabilities.skip(holepunch, placement: .host)?.kind == .placement)
    #expect(Capabilities.skip(holepunch, placement: .network) == nil)
    #expect(Capabilities.skip(holepunch.with { $0.client = .deluge }, placement: .network)?.kind == .network)
    #expect(Capabilities.skip(Cell(client: .transmission, direction: .swirlSends, transport: .utp, discovery: .holepunch), placement: .network)?.kind == .unsupported)
    #expect(Matrix.cells(.nightly, clients: [.qbittorrent]).filter { $0.discovery == .holepunch }.allSatisfy { $0.transport == .utp })
    // The DHT over IPv6, where the other client has it too.
    let dht6 = Cell(client: .qbittorrent, direction: .swirlSends, family: .v6, discovery: .dht)
    #expect(Matrix.cells(.nightly, clients: [.qbittorrent]).contains(dht6))
    #expect(Capabilities.skip(dht6, placement: .network) == nil)
    #expect(Capabilities.skip(dht6.with { $0.client = .rtorrent }, placement: .network)?.kind == .unsupported)
    #expect(Capabilities.swirlLacks.isEmpty)
    let v2 = Cell(client: .transmission, direction: .swirlSends, format: .v2)
    #expect(Capabilities.skip(v2, placement: .host)?.kind == .unsupported)
    // Deluge reads a link's v1 hash alone; it seeds a v2 torrent from its file all the same.
    let v2Link = Cell(client: .deluge, direction: .swirlSends, format: .v2, start: .magnet)
    #expect(Capabilities.skip(v2Link, placement: .network)?.kind == .unsupported)
    #expect(Capabilities.skip(v2Link.with { $0.direction = .swirlReceives }, placement: .network) == nil)
    #expect(Capabilities.skip(v2Link.with { $0.client = .qbittorrent }, placement: .network) == nil)
    let base = Cell(client: .aria2, direction: .swirlSends)
    #expect(Capabilities.skip(base, placement: .host) == nil)
    // A tracker works on the Mac too: the other client connects to Swirl's face.
    let tracker = Cell(client: .transmission, direction: .swirlReceives, discovery: .tracker)
    #expect(Capabilities.skip(tracker, placement: .host) == nil)
  }

  @Test func privateTorrentsHaveEverythingElseOn() {
    let cell = Cell(client: .transmission, direction: .swirlReceives, discovery: .privateTracker)
    #expect(Matrix.cells(.quick).contains { $0.discovery == .privateTracker })
    #expect(Capabilities.skip(cell, placement: .host) == nil && Capabilities.skip(cell, placement: .network) == nil)
    // The other client is inside the network either way, with what a private torrent mustn't use (BEP 27) on.
    #expect(ClientSettings(for: cell) == ClientSettings(encryption: .preferred, dht: true, pex: true, lpd: true, utp: false))
  }

  @Test func timeLimitsGrowWithTheData() {
    let small = Cell(client: .qbittorrent, direction: .swirlSends)
    let slow = Cell(client: .qbittorrent, direction: .swirlSends, line: .slow)
    let canary = Cell(client: .qbittorrent, direction: .swirlSends, encryption: .off, corruption: .pieceData)
    #expect(Lane.timeout(for: slow, bytes: 3 << 20, files: 1) > Lane.timeout(for: small, bytes: 3 << 20, files: 1))
    #expect(Lane.timeout(for: small, bytes: 1 << 30, files: 1) > Lane.timeout(for: small, bytes: 1 << 20, files: 1))
    #expect(Lane.timeout(for: canary, bytes: 1 << 30, files: 1) == .seconds(90))
    // Peers that find each other by themselves take minutes for it.
    for discovery in [Discovery.dht, .pex, .lpd, .holepunch] {
      #expect(Lane.timeout(for: small.with { $0.discovery = discovery }, bytes: 3 << 20, files: 1) > Lane.timeout(for: small, bytes: 3 << 20, files: 1))
    }
  }
}
