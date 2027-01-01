import Foundation
import Testing
@testable import TorrentCore
@testable import TorrentEngine

/// A torrent file or link that's added again gives its trackers to the transfer that's there, as other clients do, but never
/// to a private torrent (BEP 27): not from a file, not from a link, and not while a link's metadata is still on its way.
/// Watched folders, feeds, the apps, the Android bridge and remote control all add through the same two ways.
@Suite("Trackers of a torrent added again", .serialized, .timeLimit(.minutes(1)))
struct DuplicateTrackerTests {
  private let workspace = LoopbackTransferTests.Workspace()
  private static let own = "udp://own.tracker.test:1337/announce"
  private static let foreign = "udp://foreign.tracker.test:6969/announce"

  /// The same torrent twice, with its own tracker and with a foreign one. Trackers aren't part of the info dictionary, so
  /// both have the same info hash.
  private func torrent(isPrivate: Bool) throws -> (own: Data, foreign: Data, info: TorrentInfo) {
    var options = TorrentCreator.Options()
    options.format = .v1
    options.isPrivate = isPrivate
    options.trackerTiers = [[Self.own]]
    let own = try TorrentCreator().create(from: try workspace.makeContent(), options: options)
    let info = try Metainfo(data: own).info
    return (own, Metainfo(info: info, trackerTiers: [[Self.foreign]]).encoded(), info)
  }

  private func session() async throws -> TorrentSession {
    try FileManager.default.createDirectory(at: workspace.leechDirectory, withIntermediateDirectories: true)
    let session = workspace.session("again", directory: workspace.leechDirectory, encryption: .disabled)
    await session.start()
    return session
  }

  private static var paused: AddTorrentOptions {
    var options = AddTorrentOptions()
    options.startPaused = true
    return options
  }

  private static func trackers(_ session: TorrentSession, _ id: TorrentID) async -> Set<String> {
    Set((await session.details(for: id)?.trackers ?? []).map(\.url))
  }

  private static func link(_ id: TorrentID, tracker: String) -> String { "magnet:?xt=urn:btih:\(id.rawValue)&tr=\(tracker)" }

  @Test func aPrivateTorrentAddedAgainKeepsOnlyItsOwnTrackers() async throws {
    defer { workspace.cleanup() }
    let made = try torrent(isPrivate: true)
    let session = try await session()
    defer { Task { await session.shutdown() } }
    let id = try await session.add(torrentFile: made.own, options: Self.paused)
    await #expect(throws: SessionError.self) { try await session.add(torrentFile: made.foreign, options: Self.paused) }
    await #expect(throws: SessionError.self) { try await session.add(magnet: Self.link(id, tracker: Self.foreign), options: Self.paused) }
    #expect(await Self.trackers(session, id) == [Self.own])
    await session.shutdown()
  }

  @Test func aPublicTorrentAddedAgainTakesTheOtherTrackers() async throws {
    defer { workspace.cleanup() }
    let made = try torrent(isPrivate: false)
    let session = try await session()
    defer { Task { await session.shutdown() } }
    let id = try await session.add(torrentFile: made.own, options: Self.paused)
    await #expect(throws: SessionError.self) { try await session.add(torrentFile: made.foreign, options: Self.paused) }
    #expect(await Self.trackers(session, id) == [Self.own, Self.foreign])
    await session.shutdown()
  }

  /// Before a link's metadata is here, nobody knows whether its torrent is private: the trackers of the same link added
  /// again wait for it, and only a public torrent gets them.
  @Test(arguments: [true, false])
  func aLinkAddedAgainBeforeItsMetadataWaitsForIt(isPrivate: Bool) async throws {
    defer { workspace.cleanup() }
    let made = try torrent(isPrivate: isPrivate)
    let session = try await session()
    defer { Task { await session.shutdown() } }
    let id = made.info.infoHashes.id
    #expect(try await session.add(magnet: Self.link(id, tracker: Self.own), options: Self.paused) == id)
    await #expect(throws: SessionError.self) { try await session.add(magnet: Self.link(id, tracker: Self.foreign), options: Self.paused) }
    #expect(await Self.trackers(session, id) == [Self.own])
    let controller = try #require(await session.controllers[id])
    await controller.installMetadata(made.info.rawInfo)
    let expected: Set<String> = isPrivate ? [Self.own] : [Self.own, Self.foreign]
    #expect(await SeedingTests.eventually(within: 10) { await Self.trackers(session, id) == expected })
    #expect(await controller.trackerUse.held.isEmpty)
    if isPrivate {
      // A torrent file with a foreign tracker doesn't add it later either.
      await #expect(throws: SessionError.self) { try await session.add(torrentFile: made.foreign, options: Self.paused) }
      #expect(await Self.trackers(session, id) == [Self.own])
    }
    await session.shutdown()
  }
}
