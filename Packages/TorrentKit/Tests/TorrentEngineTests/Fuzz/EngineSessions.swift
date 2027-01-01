import Foundation
import Network
import Synchronization
@testable import TorrentCore
@testable import TorrentEngine

extension EngineFuzz {
  // MARK: The lab

  /// What the exchanges keep between inputs: torrents whose every byte is known, a session that seeds them and plays them,
  /// one that downloads them again for every input, one that's never started for the library, and a folder for each input.
  /// The sessions reach nothing but what the lab runs on this Mac.
  actor FuzzLab {
    static let shared = FuzzLab()

    /// A torrent made here, and every byte of its piece space, padding included.
    struct Torrent: Sendable {
      let data: Data
      let metainfo: Metainfo
      let span: Data

      var info: TorrentInfo { metainfo.info }

      /// What belongs at a place in a piece, or nil where the torrent has no such place.
      func bytes(piece: Int, offset: Int, length: Int) -> Data? {
        guard piece >= 0, piece < info.pieceCount, offset >= 0, length >= 0, offset <= info.pieceSize(piece) - length else { return nil }
        let start = piece * info.pieceLength + offset
        return Data(span[start..<start + length])
      }

      func file(_ index: Int) -> Data? {
        guard info.files.indices.contains(index) else { return nil }
        return Data(span[Int(info.files[index].offset)..<Int(info.files[index].endOffset)])
      }
    }

    /// The session that seeds every torrent of the lab, and the address of its player.
    struct Seeding: Sendable {
      let session: TorrentSession
      let ids: [TorrentID]
      let streamPort: UInt16
      /// The secret part of each file's address, by "<torrent's ID>/<file's number>": the player gives every file its own.
      let secrets: [String: String]
    }

    /// A torrent that the downloading session gets for one input, into a folder of its own.
    struct Download: Sendable {
      let session: TorrentSession
      let id: TorrentID
      let controller: TorrentController
      let folder: URL
    }

    let root = FileManager.default.temporaryDirectory.appending(path: "SwirlFuzz-\(UUID().uuidString)")
    /// The ports where the lab plays a peer, which its sessions may connect to.
    nonisolated let ports = LabPorts()
    private var made: [Torrent]?
    private var seeding: Task<Seeding?, Never>?
    private var downloading: Task<TorrentSession?, Never>?
    private var library: Task<TorrentSession, Never>?
    private var folders = 0

    /// A torrent of each format, of the same few files with different bytes.
    func torrents() -> [Torrent] {
      if let made { return made }
      var torrents: [Torrent] = []
      for (number, format) in [TorrentCreator.Format.v1, .hybrid, .v2].enumerated() {
        guard let torrent = try? Self.make(number, format, in: root.appending(path: "seed")) else { break }
        torrents.append(torrent)
      }
      made = torrents
      return torrents
    }

    /// A new empty folder.
    func scratch() -> URL {
      folders += 1
      let folder = root.appending(path: "scratch/\(folders)")
      try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
      return folder
    }

    /// A session that's never started: what's restored in it stays where it is, and nothing goes out.
    func librarySession() async -> TorrentSession {
      let task = library ?? Task { [root, ports] in await Self.makeSession("library", in: root, ports: ports) }
      library = task
      return await task.value
    }

    /// The seeder, once it found its files by checking them. Nil where it can't run.
    func seeder() async -> Seeding? {
      let torrents = self.torrents()
      let task = seeding ?? Task { [root, ports] in await Self.seed(torrents, in: root, ports: ports) }
      seeding = task
      return await task.value
    }

    /// The torrent, added to the downloading session from its file, or from a link, so that the metadata has to come from
    /// a peer. Nil if it doesn't get to take peers.
    func download(_ torrent: Torrent, fromLink: Bool) async -> Download? {
      let task: Task<TorrentSession?, Never>
      if let downloading {
        task = downloading
      } else {
        task = Task { [root, ports] in
          let session = await Self.makeSession("download", in: root, ports: ports)
          await session.start()
          return session
        }
        downloading = task
      }
      guard let session = await task.value else { return nil }
      let folder = scratch()
      var options = AddTorrentOptions()
      options.saveDirectory = folder
      var added: TorrentID?
      if fromLink {
        added = try? await session.add(magnet: MagnetLink.magnetURI(for: torrent.info, trackers: []), options: options)
      } else {
        added = try? await session.add(torrentFile: torrent.data, options: options)
      }
      guard let id = added, let controller = await session.controllers[id] else {
        if let added { await session.remove([added], deleteData: true) }
        try? FileManager.default.removeItem(at: folder)
        return nil
      }
      let download = Download(session: session, id: id, controller: controller, folder: folder)
      for _ in 0..<300 {
        if await controller.takesPeers { return download }
        try? await Task.sleep(for: .milliseconds(10))
      }
      await finish(download)
      return nil
    }

    /// Removes an input's download, with its files.
    func finish(_ download: Download) async {
      await download.session.remove([download.id], deleteData: true)
      try? FileManager.default.removeItem(at: download.folder)
    }

    /// Ends the sessions and deletes everything the lab made.
    func shutdown() async {
      if let session = await seeding?.value?.session { await session.shutdown() }
      if let session = await downloading?.value { await session.shutdown() }
      if let session = await library?.value { await session.shutdown() }
      seeding = nil
      downloading = nil
      library = nil
      made = nil
      try? FileManager.default.removeItem(at: root)
    }

    /// A session that reaches nothing but the lab: no DHT, no Local Peer Discovery, no encryption in the way of the scripted
    /// peers, and a policy that refuses every address but theirs.
    private static func makeSession(_ name: String, in root: URL, ports: LabPorts) async -> TorrentSession {
      var configuration = SessionConfiguration(downloadDirectory: root.appending(path: name))
      configuration.listenPort = UInt16.random(in: 40_000...60_000)
      configuration.dhtEnabled = false
      configuration.lpdEnabled = false
      configuration.encryption = .disabled
      let session = TorrentSession(configuration: configuration, databaseURL: root.appending(path: "\(name).sqlite"))
      await session.network.factory.setPolicy(OnlyTheLab(ports: ports))
      return session
    }

    private static func seed(_ torrents: [Torrent], in root: URL, ports: LabPorts) async -> Seeding? {
      guard torrents.count == 3 else { return nil }
      let session = await makeSession("seed", in: root, ports: ports)
      await session.start()
      var ids: [TorrentID] = []
      for torrent in torrents {
        guard let id = try? await session.add(torrentFile: torrent.data), await isSeeding(session, id) else { break }
        ids.append(id)
      }
      // The player starts with the first address that's asked for.
      var secrets: [String: String] = [:], player: UInt16?
      for (id, torrent) in zip(ids, torrents) {
        for index in torrent.info.files.indices {
          guard let url = await session.streamURL(for: id, file: index), url.pathComponents.count > 1 else { continue }
          secrets["\(id.rawValue)/\(index)"] = url.pathComponents[1]
          player = player ?? url.port.flatMap { UInt16(exactly: $0) }
        }
      }
      guard ids.count == torrents.count, let port = player, !secrets.isEmpty else {
        await session.shutdown()
        return nil
      }
      return Seeding(session: session, ids: ids, streamPort: port, secrets: secrets)
    }

    private static func isSeeding(_ session: TorrentSession, _ id: TorrentID) async -> Bool {
      for _ in 0..<600 {
        if let snapshot = await session.details(for: id)?.snapshot, snapshot.isComplete, snapshot.activity == .seeding { return true }
        try? await Task.sleep(for: .milliseconds(50))
      }
      return false
    }

    /// Files of known bytes in the seeder's folder, and a torrent of them without trackers, so that only the lab's peers are
    /// ever asked for anything.
    private static func make(_ number: Int, _ format: TorrentCreator.Format, in folder: URL) throws -> Torrent {
      let content = folder.appending(path: "Fuzz \(number)")
      var state = UInt32(number + 1) &* 2_654_435_761
      for (name, size) in [("photos/a.raw", 70_000), ("photos/b.raw", 33_333), ("notes.txt", 1_234), ("empty.txt", 0)] {
        let url = content.appending(path: name)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(
          (0..<size).map { _ in
            state = state &* 1_664_525 &+ 1_013_904_223
            return UInt8(truncatingIfNeeded: state >> 24)
          }
        ).write(to: url)
      }
      var options = TorrentCreator.Options()
      options.format = format
      options.pieceLength = 16_384
      options.creationDate = nil
      let data = try TorrentCreator().create(from: content, options: options)
      let metainfo = try Metainfo(data: data)
      var span = Data(count: Int(metainfo.info.spanLength))
      for file in metainfo.info.files where !file.isPadding && file.length > 0 {
        let bytes = try Data(contentsOf: content.appending(path: file.relativePath))
        guard bytes.count == Int(file.length) else { throw CocoaError(.fileReadCorruptFile) }
        span.replaceSubrange(Int(file.offset)..<Int(file.endOffset), with: bytes)
      }
      return Torrent(data: data, metainfo: metainfo, span: span)
    }
  }

  /// Ports on this Mac where the lab plays a peer.
  final class LabPorts: Sendable {
    private let open = Mutex<Set<UInt16>>([])
    func add(_ port: UInt16) { open.withLock { _ = $0.insert(port) } }
    func remove(_ port: UInt16) { open.withLock { _ = $0.remove(port) } }
    func contains(_ port: UInt16) -> Bool { open.withLock { $0.contains(port) } }
  }

  /// Lets the lab's sessions listen, take connections from this Mac, and connect only to the peers the lab plays. Whatever
  /// addresses strangers' messages name, nothing else is ever contacted, on this Mac or anywhere.
  struct OnlyTheLab: NetworkPolicy {
    let ports: LabPorts

    func decide(_ request: NetworkRequest) -> NetworkDecision {
      switch (request.direction, request.target) {
      case (.listening, .port): .direct
      case (.incoming, .address(let address)) where address.isLoopback: .direct
      case (.outgoing, .address(let address)) where address.isLoopback && ports.contains(address.port): .direct
      default: .refused("Only the lab's own peers, while fuzzing.")
      }
    }
  }

  // MARK: The player

  /// The streaming server, with whatever a program on this device could send it. The input's first byte picks a torrent and its
  /// second a file. In the rest, byte 1 stands for the secret of that file's address, 2 for the torrent's ID, 3 for this Mac
  /// with the port and 4 for the file's number, so that changed requests still reach the files. What's served has to be the
  /// file's own bytes, and only to a request that carries the secret of the file it names and says it's for this device.
  static func streamRequest(_ input: Data) async throws {
    let lab = FuzzLab.shared
    guard let seeding = await lab.seeder() else { return }
    let torrents = await lab.torrents()
    var bytes = Bytes(input)
    let choice = Int(bytes.byte()) % seeding.ids.count, id = seeding.ids[choice]
    let file = Int(bytes.byte()) % max(torrents[choice].info.files.count, 1)
    let secret = seeding.secrets["\(id.rawValue)/\(file)"] ?? ""
    var request = Data()
    for byte in bytes.rest() {
      switch byte {
      case 1: request += Data(secret.utf8)
      case 2: request += Data(id.rawValue.utf8)
      case 3: request += Data("127.0.0.1:\(seeding.streamPort)".utf8)
      case 4: request += Data(String(file).utf8)
      default: request.append(byte)
      }
    }
    let channel = TCPChannel(to: PeerAddress(host: "127.0.0.1", port: seeding.streamPort))
    defer { channel.close() }
    guard (try? await channel.open(timeout: .seconds(5))) != nil else { return }
    try? await channel.send(request)
    // Without the end of a header the server waits for more, and closing tells it there's none. Past its limit it ends by itself.
    guard request.range(of: Data("\r\n\r\n".utf8)) != nil || request.count >= 16 * 1024 else { return }
    let limit = channel.closeAfter(.seconds(20))
    defer { limit.cancel() }
    var answer = Data()
    while answer.count <= 1 << 20, let more = try? await channel.receive(upTo: 65_536), !more.isEmpty { answer += more }
    try checkStream(answer, request: request, secrets: seeding.secrets) { name in
      // As the player finds it: IDs are in small letters.
      seeding.ids.firstIndex { $0 == TorrentID(rawValue: name) }.map { torrents[$0] }
    }
  }

  /// What every answer of the player has to be like.
  private static func checkStream(_ answer: Data, request: Data, secrets: [String: String], torrent: (String) -> FuzzLab.Torrent?) throws {
    guard !answer.isEmpty else { return }
    guard let end = answer.range(of: Data("\r\n\r\n".utf8)) else { throw Violation("the player sent an answer without the end of its header") }
    let head = String(decoding: answer[..<end.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
    let body = answer[end.upperBound...]
    var fields: [String: String] = [:]
    for line in head.dropFirst() {
      guard let colon = line.firstIndex(of: ":") else { continue }
      fields[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
    }
    let status = head.first.flatMap { Int($0.dropFirst(9).prefix(3)) } ?? 0
    switch status {
    case 404, 416:
      guard body.isEmpty else { throw Violation("the player sent \(body.count) bytes with a \(status)") }
    case 200, 206:
      // The request as the player reads it.
      let lines = String(decoding: request, as: UTF8.self).components(separatedBy: "\r\n")
      let target = lines.first?.split(separator: " ") ?? []
      let parts = target.count > 1 ? target[1].split(separator: "/").map(String.init) : []
      let host = lines.dropFirst().first { $0.lowercased().hasPrefix("host:") }?.dropFirst(5).trimmingCharacters(in: .whitespaces) ?? ""
      let method = target.first.map(String.init) ?? ""
      guard method == "GET" || method == "HEAD" else { throw Violation("the player served a \(method) request") }
      guard parts.count >= 3, parts[0] == secrets["\(parts[1])/\(parts[2])"] else { throw Violation("the player served a request without its file's secret") }
      guard host == "127.0.0.1" || host.hasPrefix("127.0.0.1:") else { throw Violation("the player served a request for \(host)") }
      guard let index = Int(parts[2]), let file = torrent(parts[1])?.file(index) else { throw Violation("the player served a file that wasn't asked for") }
      guard let length = fields["content-length"].flatMap({ Int($0) }) else { throw Violation("the player's answer has no length") }
      var range = 0..<file.count
      if status == 206 {
        let spec = fields["content-range"] ?? ""
        let numbers = spec.dropFirst("bytes ".count).split { $0 == "-" || $0 == "/" }.compactMap { Int($0) }
        guard spec.hasPrefix("bytes "), numbers.count == 3, numbers[2] == file.count, numbers[0] <= numbers[1], numbers[1] < file.count else {
          throw Violation("the player sent the range \(spec) of a file of \(file.count) bytes")
        }
        range = numbers[0]..<numbers[1] + 1
      }
      guard length == range.count, !range.isEmpty else { throw Violation("the player said \(length) bytes for \(range.count)") }
      guard body == (method == "HEAD" ? Data() : file[range]) else { throw Violation("the player sent \(body.count) bytes that aren't the file's \(range)") }
    default:
      throw Violation("the player answered \(head.first ?? "")")
    }
  }

  static var streamSeeds: [Data] {
    // Each with the file whose secret byte 1 stands for, and which byte 4 names.
    let requests: [(UInt8, String)] = [
      (3, "GET /\u{1}/\u{2}/\u{4}/a.raw HTTP/1.1\r\nHost: \u{3}\r\nRange: bytes=0-99\r\n\r\n"),
      (2, "GET /\u{1}/\u{2}/\u{4}/b.raw HTTP/1.1\r\nHost: 127.0.0.1\r\nRange: bytes=16000-\r\n\r\n"),
      (1, "HEAD /\u{1}/\u{2}/\u{4}/notes.txt HTTP/1.1\r\nHost: \u{3}\r\n\r\n"), (1, "GET /\u{1}/\u{2}/\u{4}/notes.txt HTTP/1.1\r\nHost: \u{3}\r\nRange: bytes=-10\r\n\r\n"),
      (0, "GET /\u{1}/\u{2}/\u{4}/empty.txt HTTP/1.1\r\nHost: \u{3}\r\n\r\n"),
      (3, "GET /\u{1}/\u{2}/\u{4}/a.raw HTTP/1.1\r\nhost:\u{3}\r\nRange: bytes=9-5\r\nRange: bytes=1-2\r\n\r\n"),
      (2, "GET /\u{1}/\u{2}/\u{4}/x HTTP/1.1\r\nHost: \u{3}\r\nRange: bytes=0-0,5-9\r\n\r\n"), (3, "POST /\u{1}/\u{2}/\u{4}/a.raw HTTP/1.1\r\nHost: \u{3}\r\n\r\n"),
      (3, "GET /\u{1}/\u{2}/\u{4}/a.raw HTTP/1.1\r\nHost: 127.0.0.1.evil.example\r\n\r\n"), (3, "GET /0000/\u{2}/\u{4}/a.raw HTTP/1.1\r\nHost: \u{3}\r\n\r\n"),
      (0, "GET /\u{1}/\u{2}/-1/a HTTP/1.1\r\nHost: \u{3}\r\n\r\n"),
      (0, "GET /\u{1}/\u{2}/99999999999999999999/a HTTP/1.1\r\nHost: \u{3}\r\nRange: bytes=-99999999999999999999\r\n\r\n"),
      (3, "GET /\u{1}/\u{2}/\u{4} HTTP/1.1\r\nHost: \u{3}\r\nRange: bytes=0-\r\n\r\n"), (0, "GET\r\n\r\n"), (3, "GET /\u{1}/\u{2}/\u{4}/a.raw HTTP/1.1\r\nHost: \u{3}\r\n"),
    ]
    return requests.enumerated().map { Data([UInt8($0.offset % 3), $0.element.0]) + Data($0.element.1.utf8) }
  }

  // MARK: A scripted peer

  /// Where the scripted peer plays, as what.
  private enum Role: UInt8 {
    /// It downloads from the lab's seeder.
    case leech
    /// It seeds to a new download, and connects to it.
    case seed
    /// It seeds to a new download, which connects to it.
    case called
    /// It seeds to a new download from a link, which needs the metadata from it first.
    case metadata
  }

  /// What the script tells the peer to do next, one byte each, followed by what the step needs.
  private enum Op: UInt8, CaseIterable {
    case say, frame, raw, answer, behave, pause, reconnect, flood, trickle, extend, metadata, gossip, hashes, claim, stall, cancel
  }

  private struct Stage: Sendable {
    let role: Role
    let torrent: FuzzLab.Torrent
    let session: TorrentSession
    let id: TorrentID
    let controller: TorrentController
    let download: FuzzLab.Download?
  }

  /// A peer that the input plays against a session over the loopback interface, step by step (see `Op`): it downloads from
  /// the lab's seeder, or seeds to a download of the lab's, which it connects to, which connects to it, or which only has a
  /// link and needs the metadata from it. It answers honestly until the script makes it lie, and changes its behaviour as
  /// often as the script does. Whatever it does, the engine has to keep to the protocol, a download may only ever hold true
  /// pieces and the true metadata, and the seeder keeps everything it has.
  static func peerSequence(_ input: Data) async throws {
    var bytes = Bytes(input)
    let lab = FuzzLab.shared
    let torrents = await lab.torrents()
    guard torrents.count == 3 else { return }
    let setup = bytes.byte()
    let role = Role(rawValue: setup % 4) ?? .leech, choice = Int(setup >> 2) % 3
    let stage: Stage
    if role == .leech {
      guard let seeding = await lab.seeder(), let controller = await seeding.session.controllers[seeding.ids[choice]] else { return }
      // Every input's peer is a new one, but they all come from this Mac.
      await controller.forgetBans()
      stage = Stage(role: role, torrent: torrents[choice], session: seeding.session, id: seeding.ids[choice], controller: controller, download: nil)
    } else {
      guard let download = await lab.download(torrents[choice], fromLink: role == .metadata) else { return }
      stage = Stage(role: role, torrent: torrents[choice], session: download.session, id: download.id, controller: download.controller, download: download)
    }
    var failure: (any Error)?
    do {
      try await play(&bytes, on: stage, ports: lab.ports)
      try await checkAfterwards(stage)
    } catch {
      failure = error
    }
    if let download = stage.download { await lab.finish(download) }
    if let failure { throw failure }
  }

  private static func play(_ bytes: inout Bytes, on stage: Stage, ports: LabPorts) async throws {
    let door = stage.role == .called ? await PeerDoor.open(ports: ports) : nil
    defer { door?.close() }
    guard stage.role != .called || door != nil else { return }
    var peerID = Data("-FZ0001-".utf8) + padded(bytes.bytes(12), to: 12)
    guard var wire = await connect(&bytes, stage, door: door, peerID: peerID) else { return }
    let info = stage.torrent.info, deadline = ContinuousClock.now + .seconds(4)
    var lie: UInt8 = 0, steps = 0
    while steps < 48, !bytes.isEmpty, ContinuousClock.now < deadline {
      steps += 1
      switch Op(rawValue: bytes.byte() % 16) ?? .pause {
      case .say: await wire.say(message(&bytes, stage.torrent))
      case .frame:
        // Whatever it is: the engine reads it the way this does, or this can't know what the engine made of it.
        let body = bytes.chunk()
        if let message = try? PeerMessage.decode(body) { wire.note(message) } else if !body.isEmpty { wire.distrust() }
        var framed = Data()
        framed.appendBE(UInt32(body.count))
        await wire.send(framed + body)
      case .raw:
        wire.distrust()
        await wire.send(bytes.chunk())
      case .answer: await answer(wire, &bytes, lie: lie)
      case .behave: lie = bytes.byte()
      case .pause: try? await Task.sleep(for: .milliseconds(Int(bytes.byte() % 40)))
      case .reconnect:
        wire.close()
        await wire.finished()
        if let problem = wire.problem { throw Violation(problem) }
        if bytes.bool() { peerID = Data("-FZ0001-".utf8) + padded(bytes.bytes(12), to: 12) }
        guard let next = await connect(&bytes, stage, door: door, peerID: peerID) else { return }
        wire = next
      case .flood: await flood(wire, &bytes)
      case .trickle:
        let said = message(&bytes, stage.torrent)
        wire.note(said)
        let data = said.encoded()
        for byte in data.prefix(24) {
          await wire.send(Data([byte]))
          try? await Task.sleep(for: .milliseconds(1))
        }
        await wire.send(Data(data.dropFirst(24)))
      case .extend: await wire.say(.extended(id: 0, payload: extensionHandshake(&bytes, stage)))
      case .metadata: await metadata(wire, &bytes, lie: lie)
      case .gossip:
        let peers = (0..<1 + bytes.number(below: 8)).map { _ in gossiped(&bytes) }
        await wire.say(.extended(id: wire.engineID("ut_pex", usual: ExtensionHandshake.ourPEXID), payload: PEXMessage(added: peers, dropped: []).encoded()))
      case .hashes: await hashes(wire, &bytes, lie: lie)
      case .claim: await wire.say(claim(&bytes, info))
      case .stall: wire.stall(.milliseconds(Int(bytes.byte()) * 2))
      case .cancel:
        let made = BlockRequest(piece: bytes.number(below: info.pieceCount), offset: 0, length: PiecePicker.blockSize)
        await wire.say(.cancel(wire.anyAsked() ?? made))
      }
    }
    // A moment for the engine's last answers.
    try? await Task.sleep(for: .milliseconds(30))
    wire.close()
    await wire.finished()
    if let problem = wire.problem { throw Violation(problem) }
  }

  /// Opens a connection to the engine, or takes the one the engine opens, and says hello the way the script says.
  private static func connect(_ bytes: inout Bytes, _ stage: Stage, door: PeerDoor?, peerID: Data) async -> Wire? {
    let channel: TCPChannel
    if let door {
      await stage.session.addPeer(stage.id, address: PeerAddress(host: "127.0.0.1", port: door.port))
      guard let accepted = await door.next(within: .seconds(2)) else { return nil }
      channel = accepted
    } else {
      channel = TCPChannel(to: PeerAddress(host: "127.0.0.1", port: await stage.session.listeningPort))
    }
    guard (try? await channel.open(timeout: .seconds(3))) != nil else {
      channel.close()
      return nil
    }
    let variant = bytes.byte()
    let (hello, isRight) = handshake(variant, stage.torrent, &bytes, peerID: peerID)
    let wire = Wire(channel, torrent: stage.torrent, role: stage.role, hello: hello, isRight: isRight)
    wire.startReading()
    if variant & 0x10 != 0 {
      // In two parts, with a moment between them.
      let cut = 1 + bytes.number(below: hello.count - 1)
      await wire.send(Data(hello.prefix(cut)))
      try? await Task.sleep(for: .milliseconds(Int(bytes.byte() % 20)))
      await wire.send(Data(hello.dropFirst(cut)))
    } else {
      await wire.send(hello)
    }
    return wire
  }

  /// The handshake: for the torrent by either of its hashes or for another one, with its own reserved bits or the script's,
  /// whole or damaged. Says whether a session should take it.
  private static func handshake(_ variant: UInt8, _ torrent: FuzzLab.Torrent, _ bytes: inout Bytes, peerID: Data) -> (Data, Bool) {
    let hashes = torrent.info.infoHashes
    var hash = hashes.wire
    switch variant % 4 {
    case 2: hash = hashes.v2Truncated ?? hash
    case 3: hash = padded(bytes.bytes(20), to: 20)
    default: break
    }
    var hello = Handshake.ours(infoHash: hash, peerID: peerID, supportsV2: hashes.v2 != nil).encoded()
    if variant & 4 != 0 {
      let reserved = bytes.bytes(8)
      hello.replaceSubrange(20..<20 + reserved.count, with: reserved)
    }
    var isRight = [hashes.v1, hashes.v2Truncated].contains(hash)
    if variant & 8 != 0 {
      hello[bytes.number(below: 20)] ^= 1 + bytes.byte() % 255
      isRight = false
    }
    return (hello, isRight)
  }

  /// A message of the protocol, mostly about the torrent's real pieces and blocks, sometimes with any numbers at all.
  private static func message(_ bytes: inout Bytes, _ torrent: FuzzLab.Torrent) -> PeerMessage {
    let info = torrent.info
    func piece() -> Int { bytes.byte() % 16 == 0 ? Int(bytes.uint32()) : bytes.number(below: info.pieceCount) }
    func block() -> BlockRequest {
      let index = piece()
      guard index < info.pieceCount, bytes.byte() % 8 != 0 else { return BlockRequest(piece: index, offset: Int(bytes.uint32()), length: Int(bytes.uint32())) }
      let size = info.pieceSize(index)
      let offset = bytes.number(below: (size + PiecePicker.blockSize - 1) / PiecePicker.blockSize) * PiecePicker.blockSize
      return BlockRequest(piece: index, offset: offset, length: min(PiecePicker.blockSize, size - offset))
    }
    switch bytes.byte() % 16 {
    case 0: return .keepAlive
    case 1: return .choke
    case 2: return .unchoke
    case 3: return .interested
    case 4: return .notInterested
    case 5: return .have(piece())
    case 6: return claim(&bytes, info)
    case 7, 8: return .request(block())
    case 9: return .cancel(block())
    case 10: return .port(bytes.word())
    case 11: return .suggest(piece())
    case 12: return .allowedFast(piece())
    case 13: return .reject(block())
    case 14: return .piece(index: piece(), begin: Int(bytes.word()), block: bytes.chunk())
    default: return .extended(id: bytes.byte(), payload: bytes.chunk())
    }
  }

  /// What the peer says it has: everything, nothing, a few pieces, or one.
  private static func claim(_ bytes: inout Bytes, _ info: TorrentInfo) -> PeerMessage {
    switch bytes.byte() % 5 {
    case 0: return .haveAll
    case 1: return .bitfield(Bitfield(count: info.pieceCount, allSet: true).bytes)
    case 2:
      var bits = Bitfield(count: info.pieceCount)
      for _ in 0..<1 + bytes.number(below: 4) { bits[bytes.number(below: info.pieceCount)] = true }
      return .bitfield(bits.bytes)
    case 3: return .have(bytes.number(below: info.pieceCount))
    default: return .haveNone
    }
  }

  /// Many requests at once: for blocks one after the other from a piece on, or for the same block again and again.
  private static func flood(_ wire: Wire, _ bytes: inout Bytes) async {
    let info = wire.torrent.info
    let count = 1 + Int(bytes.byte() % 64), isSame = bytes.bool()
    var piece = bytes.number(below: info.pieceCount), offset = 0, data = Data()
    for _ in 0..<count {
      let size = info.pieceSize(piece)
      let message = PeerMessage.request(BlockRequest(piece: piece, offset: offset, length: min(PiecePicker.blockSize, size - offset)))
      wire.note(message)
      data += message.encoded()
      guard !isSame else { continue }
      offset += PiecePicker.blockSize
      if offset >= size {
        offset = 0
        piece = (piece + 1) % info.pieceCount
      }
    }
    await wire.send(data)
  }

  /// Answers the engine's requests for blocks the way the peer behaves now: with the truth, or damaged, short, long, in the
  /// wrong place or for another piece, refused, or not at all.
  private static func answer(_ wire: Wire, _ bytes: inout Bytes, lie: UInt8) async {
    let torrent = wire.torrent, count = 1 + Int(bytes.byte() % 16)
    var pending = wire.takeRequests(count)
    // The engine may still be on its way to asking.
    for _ in 0..<15 where pending.isEmpty {
      try? await Task.sleep(for: .milliseconds(2))
      pending = wire.takeRequests(count)
    }
    var data = Data()
    for request in pending {
      guard var block = torrent.bytes(piece: request.piece, offset: request.offset, length: request.length) else { continue }
      var index = request.piece, begin = request.offset
      switch lie % 8 {
      case 2 where !block.isEmpty: block[block.startIndex + bytes.number(below: block.count)] ^= 1 << (bytes.byte() % 8)
      case 3: block = Data(block.dropLast(1 + bytes.number(below: 64)))
      case 4: block += bytes.bytes(1 + bytes.number(below: 64))
      case 5: begin += 1 + bytes.number(below: 64)
      case 6: index = bytes.number(below: torrent.info.pieceCount)
      case 7:
        data += PeerMessage.reject(request).encoded()
        continue
      default: break
      }
      data += PeerMessage.piece(index: index, begin: begin, block: block).encoded()
    }
    await wire.send(data)
  }

  /// Answers the engine's requests for metadata (BEP 9) the way the peer behaves now, or asks it for some.
  private static func metadata(_ wire: Wire, _ bytes: inout Bytes, lie: UInt8) async {
    let raw = wire.torrent.info.rawInfo, size = MetadataMessage.pieceSize, pieces = (raw.count + size - 1) / size
    var messages: [MetadataMessage] = []
    let asked = wire.takeMetadataRequests()
    if asked.isEmpty {
      let piece = bytes.byte() % 8 == 0 ? Int(bytes.uint32()) - 1 : bytes.number(below: pieces)
      messages.append(bytes.bool() ? .request(piece: piece) : .data(piece: piece, totalSize: raw.count, payload: bytes.chunk()))
    }
    for piece in asked {
      guard piece >= 0, piece < pieces else {
        messages.append(.reject(piece: piece))
        continue
      }
      var payload = Data(raw.dropFirst(piece * size).prefix(size)), total = raw.count
      switch lie % 6 {
      case 2 where !payload.isEmpty: payload[payload.startIndex + bytes.number(below: payload.count)] ^= 1 << (bytes.byte() % 8)
      case 3: total = Int(bytes.uint32())
      case 4: payload = bytes.chunk()
      case 5:
        messages.append(.reject(piece: piece))
        continue
      default: break
      }
      messages.append(.data(piece: piece, totalSize: total, payload: payload))
    }
    let id = wire.engineID("ut_metadata", usual: ExtensionHandshake.ourMetadataID)
    for message in messages { await wire.say(.extended(id: id, payload: message.encoded())) }
  }

  /// Answers the engine's requests for hashes (BEP 52) the way the peer behaves now, from the torrent's piece layers, or
  /// asks it for some.
  private static func hashes(_ wire: Wire, _ bytes: inout Bytes, lie: UInt8) async {
    let torrent = wire.torrent
    var messages: [PeerMessage] = []
    let asked = wire.takeHashRequests()
    if asked.isEmpty {
      let roots = torrent.info.files.compactMap(\.piecesRoot)
      let root = roots.isEmpty || bytes.byte() % 5 == 0 ? padded(bytes.bytes(32), to: 32) : roots[bytes.number(below: roots.count)]
      func value(_ small: Int) -> Int { bytes.byte() % 8 == 0 ? Int(bytes.uint32()) : bytes.number(below: small) }
      let request = HashRequest(piecesRoot: root, baseLayer: value(4), index: value(16), length: 1 << bytes.number(below: 6), proofLayers: value(6))
      messages.append(bytes.byte() % 4 == 0 ? .hashes(request, hashes: bytes.chunk()) : .hashRequest(request))
    }
    var answers = PieceLayerAnswers()
    for request in asked {
      guard var data = answers.hashes(for: request, in: torrent.metainfo.pieceLayers, pieceLength: torrent.info.pieceLength) else {
        messages.append(.hashReject(request))
        continue
      }
      switch lie % 6 {
      case 2 where !data.isEmpty: data[data.startIndex + bytes.number(below: data.count)] ^= 1 << (bytes.byte() % 8)
      case 3: data = Data(data.dropLast(32))
      case 4: data = bytes.chunk()
      case 5:
        messages.append(.hashReject(request))
        continue
      default: break
      }
      messages.append(.hashes(request, hashes: data))
    }
    for message in messages { await wire.say(message) }
  }

  /// The extension handshake (BEP 10): with the metadata's size where the peer has the torrent, with numbers from the
  /// script, or anything at all.
  private static func extensionHandshake(_ bytes: inout Bytes, _ stage: Stage) -> Data {
    let size = stage.torrent.info.rawInfo.count
    switch bytes.byte() % 4 {
    case 0, 1:
      return ExtensionHandshake.ours(metadataSize: stage.role == .leech ? nil : size, listenPort: 6881, pexEnabled: true, uploadOnly: stage.role != .leech).encoded()
    case 2: return ExtensionHandshake.ours(metadataSize: Int(bytes.uint32()), listenPort: bytes.word(), pexEnabled: bytes.bool(), uploadOnly: bytes.bool()).encoded()
    default: return bytes.chunk()
    }
  }

  /// An address to pass on: this Mac, one for documentation, a private one, IPv6, or none at all. Only the lab's own may
  /// ever be contacted, and none of these is.
  private static func gossiped(_ bytes: inout Bytes) -> PeerAddress {
    let hosts = ["127.0.0.1", "203.0.113.\(bytes.byte())", "10.0.0.\(bytes.byte())", "::1", "2001:db8::\(bytes.byte())", "0.0.0.0"]
    return PeerAddress(host: hosts[Int(bytes.byte()) % hosts.count], port: bytes.word())
  }

  private static func padded(_ data: Data, to count: Int) -> Data { data + Data(count: max(count - data.count, 0)) }

  /// What has to hold once the peer is gone.
  private static func checkAfterwards(_ stage: Stage) async throws {
    let info = stage.torrent.info
    guard stage.download != nil else {
      guard await stage.session.details(for: stage.id)?.snapshot.isComplete == true else { throw Violation("a peer made the seeder lose what it has") }
      return
    }
    if let raw = await stage.controller.heldMetadata, raw != info.rawInfo { throw Violation("a download took metadata that isn't the torrent's") }
    for (piece, data) in await stage.controller.heldPieces(limit: 4_096) {
      guard let data else { continue }
      guard piece < info.pieceCount, data == stage.torrent.bytes(piece: piece, offset: 0, length: info.pieceSize(piece)) else {
        throw Violation("a download holds piece \(piece) as checked, and it isn't the torrent's")
      }
    }
  }

  /// One connection of the scripted peer. The engine's messages are read as they arrive and held against what this peer
  /// said: whatever it says, the engine has to keep to the protocol.
  private final class Wire: Sendable {
    private struct Seen {
      var problems: [String] = []
      /// Off once the peer sent what can't be known how the engine read, such as bytes that aren't messages.
      var isTrusted = true
      var readsAgain = ContinuousClock.now
      // What this peer said.
      var hello = Data()
      var helloIsRight = true
      var unchoked = false
      var allowedFast: Set<Int> = []
      var claimsAll = false
      var claimed: Set<Int> = []
      var asked: [BlockRequest: Int] = [:]
      var askedMetadata: Set<Int> = []
      var askedHashes: [HashRequest] = []
      var offered: [UInt8: String] = [:]
      // What the engine said, and asks for.
      var extensions: ExtensionHandshake?
      var requests: [BlockRequest] = []
      var metadataRequests: [Int] = []
      var hashRequests: [HashRequest] = []
    }

    /// Far more than any message of the engine's to a peer.
    private static let largest = 1 << 21

    let channel: TCPChannel
    let torrent: FuzzLab.Torrent
    private let role: Role
    private let seen: Mutex<Seen>
    private let reader = Mutex<Task<Void, Never>?>(nil)

    init(_ channel: TCPChannel, torrent: FuzzLab.Torrent, role: Role, hello: Data, isRight: Bool) {
      self.channel = channel
      self.torrent = torrent
      self.role = role
      var seen = Seen()
      seen.hello = hello
      seen.helloIsRight = isRight
      self.seen = Mutex(seen)
    }

    var problem: String? { seen.withLock { $0.problems.first } }

    func startReading() {
      let task = Task { await self.read() }
      reader.withLock { $0 = task }
    }

    func send(_ data: Data) async { try? await channel.send(data) }

    func say(_ message: PeerMessage) async {
      note(message)
      await send(message.encoded())
    }

    func close() {
      channel.close()
      reader.withLock { $0?.cancel() }
    }

    func finished() async { await reader.withLock { $0 }?.value }

    func distrust() { seen.withLock { $0.isTrusted = false } }
    func stall(_ duration: Duration) { seen.withLock { $0.readsAgain = .now + duration } }
    func engineID(_ name: String, usual: UInt8) -> UInt8 { seen.withLock { $0.extensions?.messageIDs[name] } ?? usual }
    func anyAsked() -> BlockRequest? { seen.withLock { s in s.asked.first { $0.value > 0 }?.key } }

    func takeRequests(_ count: Int) -> [BlockRequest] {
      seen.withLock { s in
        defer { s.requests.removeFirst(min(count, s.requests.count)) }
        return Array(s.requests.prefix(count))
      }
    }

    func takeMetadataRequests() -> [Int] {
      seen.withLock { s in
        defer { s.metadataRequests = [] }
        return s.metadataRequests
      }
    }

    func takeHashRequests() -> [HashRequest] {
      seen.withLock { s in
        defer { s.hashRequests = [] }
        return s.hashRequests
      }
    }

    /// Remembers what this peer is about to say, before the engine can answer it.
    func note(_ message: PeerMessage) {
      seen.withLock { s in
        switch message {
        case .unchoke: s.unchoked = true
        case .allowedFast(let piece): s.allowedFast.insert(piece)
        case .have(let piece): s.claimed.insert(piece)
        case .haveAll: s.claimsAll = true
        case .bitfield(let data):
          for (offset, byte) in data.prefix(1 << 12).enumerated() where byte != 0 {
            for bit in 0..<8 where byte & (0x80 >> bit) != 0 { s.claimed.insert(offset * 8 + bit) }
          }
        case .request(let request): s.asked[request, default: 0] += 1
        case .hashRequest(let request): s.askedHashes.append(request)
        case .extended(let id, let payload) where id == 0:
          let ids = (try? ExtensionHandshake(payload: payload))?.messageIDs ?? [:]
          // A number that two extensions share, or that changes what it means, can't be told apart in what the engine sends.
          if Set(ids.values).count < ids.count || ids.contains(where: { name, number in s.offered[number].map { $0 != name } ?? false }) { s.isTrusted = false }
          for (name, number) in ids where number != 0 { s.offered[number] = name }
        case .extended(let id, let payload) where id == (s.extensions?.messageIDs["ut_metadata"] ?? ExtensionHandshake.ourMetadataID):
          if case .request(let piece)? = try? MetadataMessage(payload: payload) { s.askedMetadata.insert(piece) }
        default: break
        }
      }
    }

    private func read() async {
      do {
        check(handshake: try await channel.receive(exactly: Handshake.length))
        while !Task.isCancelled {
          while seen.withLock({ ContinuousClock.now < $0.readsAgain }), !Task.isCancelled { try? await Task.sleep(for: .milliseconds(2)) }
          let length = Int(try await channel.receive(exactly: 4).uint32BE(at: 0))
          guard length <= Self.largest else { return seen.withLock { $0.problems.append("the engine sent a message of \(length) bytes") } }
          guard length > 0 else { continue }
          let body = try await channel.receive(exactly: length)
          guard let message = try? PeerMessage.decode(body) else {
            return seen.withLock { $0.problems.append("the engine sent a message that doesn't read: \(body.prefix(12).hexString)") }
          }
          observe(message)
        }
      } catch {}
    }

    private func check(handshake data: Data) {
      let hashes = [torrent.info.infoHashes.v1, torrent.info.infoHashes.v2Truncated].compactMap { $0 }
      seen.withLock { s in
        guard let handshake = try? Handshake.decode(data) else { return s.problems.append("the engine's handshake doesn't read") }
        if !hashes.contains(handshake.infoHash) {
          s.problems.append("the engine's handshake is for another torrent")
        } else if role != .called, !s.helloIsRight {
          s.problems.append("the engine answered a handshake it should have refused")
        } else if role != .called, handshake.infoHash != s.hello.dropFirst(28).prefix(20) {
          s.problems.append("the engine answered for the torrent's other hash")
        }
      }
    }

    private func observe(_ message: PeerMessage) {
      let info = torrent.info, raw = info.rawInfo, size = MetadataMessage.pieceSize
      seen.withLock { s in
        // What this peer's handshake said it supports, which is all the engine may use.
        let reserved = s.hello.dropFirst(20).prefix(8)
        let extensions = reserved.count == 8 && reserved[reserved.startIndex + 5] & 0x10 != 0
        let fast = reserved.count == 8 && reserved[reserved.startIndex + 7] & 0x04 != 0
        let v2 = reserved.count == 8 && reserved[reserved.startIndex + 7] & 0x10 != 0
        var problems: [String] = []
        switch message {
        case .piece(let index, let begin, let block):
          let request = BlockRequest(piece: index, offset: begin, length: block.count)
          if let count = s.asked[request], count > 0 {
            s.asked[request] = count - 1
          } else if s.isTrusted {
            problems.append("the engine sent \(request), which wasn't asked for")
          }
          if torrent.bytes(piece: index, offset: begin, length: block.count) != block { problems.append("the engine sent bytes for \(request) that aren't the torrent's") }
        case .request(let request):
          let fits = request.piece >= 0 && request.piece < info.pieceCount && request.offset >= 0 && request.length > 0
            && request.length <= PiecePicker.blockSize && request.offset <= info.pieceSize(request.piece) - request.length
          if !fits {
            problems.append("the engine asked for \(request), which isn't in the torrent")
          } else if s.isTrusted, !s.claimsAll, !s.claimed.contains(request.piece) {
            problems.append("the engine asked for piece \(request.piece), which this peer never said it has")
          } else if s.isTrusted, !s.unchoked, !s.allowedFast.contains(request.piece) {
            problems.append("the engine asked for \(request) while it was choked")
          }
          if s.requests.count < 1_024 { s.requests.append(request) }
        case .reject(let request):
          if !fast { problems.append("the engine refused a request without the fast extension") }
          if let count = s.asked[request], count > 0 {
            s.asked[request] = count - 1
          } else if s.isTrusted {
            problems.append("the engine refused \(request), which wasn't asked for")
          }
        case .have(let index):
          if index < 0 || index >= info.pieceCount { problems.append("the engine said it has piece \(index)") }
        case .suggest(let index), .allowedFast(let index):
          if !fast { problems.append("the engine sent \(message) without the fast extension") }
          if index < 0 || index >= info.pieceCount { problems.append("the engine named piece \(index)") }
        case .haveAll, .haveNone:
          if !fast { problems.append("the engine sent \(message) without the fast extension") }
        case .bitfield(let data):
          if let bits = Bitfield(bytes: data, count: info.pieceCount) {
            if role == .leech, !bits.isComplete { problems.append("the seeder said it lacks pieces") }
          } else {
            problems.append("the engine sent a bitfield of \(data.count) bytes for \(info.pieceCount) pieces")
          }
        case .extended(let id, let payload):
          if !extensions { problems.append("the engine sent an extension message to a peer without the extension protocol") }
          if id == 0 {
            guard let handshake = try? ExtensionHandshake(payload: payload) else {
              problems.append("the engine's extension handshake doesn't read")
              break
            }
            s.extensions = handshake
            if let said = handshake.metadataSize, said != raw.count { problems.append("the engine said the metadata has \(said) bytes, not \(raw.count)") }
          } else {
            switch s.offered[id] {
            case "ut_metadata"?:
              switch try? MetadataMessage(payload: payload) {
              case .data(let piece, let total, let data)?:
                if s.isTrusted, !s.askedMetadata.contains(piece) { problems.append("the engine sent metadata piece \(piece), which wasn't asked for") }
                if total != raw.count || piece < 0 || piece > raw.count / size || Data(raw.dropFirst(piece * size).prefix(size)) != data {
                  problems.append("the engine sent metadata that isn't the torrent's")
                }
              case .request(let piece)?: if s.metadataRequests.count < 64 { s.metadataRequests.append(piece) }
              case .reject?: break
              case nil: if s.isTrusted { problems.append("the engine sent a metadata message that doesn't read") }
              }
            case "ut_pex"?:
              if let exchange = try? PEXMessage(payload: payload) {
                if !exchange.added.allSatisfy(\.isValidPeer) { problems.append("the engine passed on an address that isn't a peer's") }
              } else if s.isTrusted {
                problems.append("the engine sent a peer exchange message that doesn't read")
              }
            case nil: if s.isTrusted { problems.append("the engine sent extension message \(id), which this peer never offered") }
            default: break
            }
          }
        case .hashRequest(let request):
          if !v2 { problems.append("the engine asked a peer without v2 for hashes") }
          if s.hashRequests.count < 64 { s.hashRequests.append(request) }
        case .hashes(let request, let hashes):
          if let index = s.askedHashes.firstIndex(of: request) {
            s.askedHashes.remove(at: index)
          } else if s.isTrusted {
            problems.append("the engine sent hashes that weren't asked for")
          }
          if hashes.isEmpty || hashes.count % 32 != 0 { problems.append("the engine sent \(hashes.count) bytes of hashes") }
        case .hashReject(let request):
          if let index = s.askedHashes.firstIndex(of: request) {
            s.askedHashes.remove(at: index)
          } else if s.isTrusted {
            problems.append("the engine refused hashes that weren't asked for")
          }
        case .unknown(let id):
          problems.append("the engine sent message \(id), which doesn't exist")
        case .keepAlive, .choke, .unchoke, .interested, .notInterested, .cancel, .port:
          break
        }
        if s.problems.count < 8 { s.problems += problems }
      }
    }
  }

  /// A port on this Mac where the scripted peer takes the connections a session makes to it.
  private final class PeerDoor: @unchecked Sendable {
    private final class Arrivals: Sendable {
      let channels = Mutex<[TCPChannel]>([])
    }

    let port: UInt16
    private let listener: NWListener
    private let arrivals: Arrivals
    private let ports: LabPorts

    private init(port: UInt16, listener: NWListener, arrivals: Arrivals, ports: LabPorts) {
      self.port = port
      self.listener = listener
      self.arrivals = arrivals
      self.ports = ports
    }

    static func open(ports: LabPorts) async -> PeerDoor? {
      let parameters = NWParameters.tcp
      parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
      guard let listener = try? NWListener(using: parameters) else { return nil }
      let arrivals = Arrivals()
      listener.newConnectionHandler = { connection in
        let channel = TCPChannel(accepted: connection)
        let isKept = arrivals.channels.withLock { channels in
          guard channels.count < 8 else { return false }
          channels.append(channel)
          return true
        }
        if !isKept { channel.close() }
      }
      let (ready, continuation) = AsyncStream<UInt16?>.makeStream()
      listener.stateUpdateHandler = { [weak listener] state in
        switch state {
        case .ready: continuation.yield(listener?.port?.rawValue)
        case .failed, .cancelled: continuation.yield(nil)
        default: break
        }
      }
      listener.start(queue: .global(qos: .utility))
      for await port in ready {
        guard let port else { break }
        ports.add(port)
        return PeerDoor(port: port, listener: listener, arrivals: arrivals, ports: ports)
      }
      listener.cancel()
      return nil
    }

    /// The next connection a session made to it, or nil if none came in time.
    func next(within limit: Duration) async -> TCPChannel? {
      let deadline = ContinuousClock.now + limit
      while ContinuousClock.now < deadline {
        if let channel = arrivals.channels.withLock({ $0.isEmpty ? nil : $0.removeFirst() }) { return channel }
        try? await Task.sleep(for: .milliseconds(2))
      }
      return nil
    }

    func close() {
      ports.remove(port)
      listener.cancel()
      let left = arrivals.channels.withLock { channels in
        defer { channels = [] }
        return channels
      }
      for channel in left { channel.close() }
    }
  }

  static var sequenceSeeds: [Data] {
    let id = Data("ABCDEFGHIJKL".utf8)
    func script(_ setup: UInt8, variant: UInt8 = 0, _ steps: [[UInt8]]) -> Data { Data([setup]) + id + Data([variant]) + Data(steps.joined()) }
    func op(_ op: Op, _ operands: UInt8...) -> [UInt8] { [op.rawValue] + operands }
    let honest: [[UInt8]] = [
      op(.extend, 0), op(.claim, 0), op(.say, 2), op(.pause, 30), op(.answer, 15), op(.pause, 20), op(.answer, 15), op(.pause, 20), op(.answer, 15),
    ]
    let lying: [[UInt8]] = [
      op(.behave, 2), op(.answer, 15, 0, 0, 3), op(.behave, 5), op(.answer, 15, 0, 9), op(.behave, 7), op(.answer, 15), op(.behave, 0), op(.pause, 30),
      op(.answer, 15),
    ]
    let asking: [[UInt8]] = [
      op(.extend, 0), op(.say, 3), op(.pause, 30), op(.flood, 7, 0, 0, 0), op(.pause, 39), op(.metadata, 1, 0, 0, 1), op(.hashes, 1, 0, 0, 1, 0, 1, 0, 0, 1, 1, 1, 1, 0, 1),
      op(.pause, 20), op(.cancel, 0, 0), op(.stall, 40), op(.flood, 3, 1, 0, 1), op(.pause, 39),
    ]
    return [
      script(0, asking), script(4, asking), script(8, asking + [op(.reconnect, 0, 0), op(.say, 3), op(.pause, 20), op(.say, 7, 1, 0, 0, 1, 0, 0), op(.pause, 30)]),
      script(1, honest + lying), script(5, honest + [op(.hashes, 0)] + lying), script(2, honest), script(10, honest + [op(.pause, 30), op(.hashes, 0)]),
      script(3, [op(.extend, 0), op(.claim, 0), op(.pause, 30), op(.metadata), op(.pause, 30), op(.metadata), op(.pause, 30), op(.hashes)] + honest),
      script(11, [op(.extend, 0), op(.claim, 0), op(.behave, 2), op(.pause, 30), op(.metadata, 0, 0), op(.behave, 0), op(.pause, 39), op(.metadata)] + honest),
      script(0, variant: 3, asking), script(4, variant: 0x0C, asking), script(5, variant: 0x14, honest),
      script(1, [op(.frame, 5, 4, 0, 0, 0, 1), op(.raw, 3, 0, 0, 0), op(.extend, 3, 4, 0x64, 0x31, 0x3A, 0x6D), op(.gossip, 2), op(.trickle, 6, 0), op(.say, 15, 9, 2, 0, 0)]),
    ]
  }
}

extension TorrentController {
  /// Forgets whom it banned. The attack tests' peers all come from this Mac, and each input's peer is a new one.
  func forgetBans() { banned.removeAll() }

  /// Whether a peer that connects now is taken.
  var takesPeers: Bool { acceptsIncoming }

  /// Its metadata, as it was hashed.
  var heldMetadata: Data? { info?.rawInfo }

  /// The pieces it holds as checked, as its storage has them.
  func heldPieces(limit: Int) async -> [(piece: Int, data: Data?)] {
    guard let info, let storage, let have = picker?.have else { return [] }
    var held: [(piece: Int, data: Data?)] = []
    for piece in have.setIndices.prefix(limit) where piece < info.pieceCount {
      let data = try? await storage.read(piece: piece, offset: 0, length: info.pieceSize(piece))
      held.append((piece, data))
    }
    return held
  }
}
