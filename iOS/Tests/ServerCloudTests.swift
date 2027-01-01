import CloudStorage
import Foundation
import RemoteKit
import RemoteModel
import Testing
@testable import Swirl

/// A paired server's cloud as this device reaches it (ServerMirror+Cloud.swift): the bridge's methods with the arguments it reads
/// (Engine+CloudManage.swift), its answers checked before they're used, only what this device's rights allow, and a folder in
/// its cloud as the place for new transfers, in the form the bridge takes (ServerAddDraft.swift).
@MainActor
@Suite struct ServerCloudTests {
  private let account = UUID(uuidString: "8C1F1E9A-5B7D-4C2A-9F3E-2D6B7A1C0E4F")!
  private let other = UUID(uuidString: "1D2E3F40-5A6B-4C7D-8E9F-A0B1C2D3E4F5")!

  /// Answers like a server would, and keeps what it was asked.
  private actor Server {
    private(set) var asked: [(method: String, arguments: JSONValue)] = []
    private let answers: [String: JSONValue]

    init(_ answers: [String: JSONValue]) { self.answers = answers }

    func answer(_ method: String, _ arguments: JSONValue) throws -> JSONValue {
      asked.append((method, arguments))
      guard let answer = answers[method] else { throw RemoteError.forbidden }
      return answer
    }

    var methods: [String] { asked.map { $0.method } }
    var arguments: [JSONValue] { asked.map { $0.arguments } }
  }

  private func cloud(_ server: Server) -> ServerCloud {
    ServerCloud(account: account) { method, arguments in try await server.answer(method, arguments) }
  }

  private var id: JSONValue { .string(account.uuidString) }

  @Test func renamesWithTheBridgesArgumentsAndTakesTheItemItAnswers() async throws {
    let server = Server(["cloud.rename": ["path": "Films/Two.mkv", "isFolder": false, "size": 12, "modified": 1_700_000_000]])
    let item = try await cloud(server).rename(CloudItem(path: "Films/One.mkv", isFolder: false, size: 12), to: "Two.mkv")
    #expect(item == CloudItem(path: "Films/Two.mkv", isFolder: false, size: 12, modified: Date(timeIntervalSince1970: 1_700_000_000)))
    #expect(await server.methods == ["cloud.rename"])
    #expect(await server.arguments == [["id": id, "path": "Films/One.mkv", "name": "Two.mkv"]])
  }

  @Test func anAnswerThatIsntAnItemIsRefused() async {
    let server = Server(["cloud.rename": ["path": 7, "isFolder": "no"]])
    await #expect(throws: ServerLinkError.self) { try await cloud(server).rename(CloudItem(path: "a", isFolder: false), to: "b") }
  }

  @Test func movesEveryItemInOneCall() async throws {
    let server = Server(["cloud.move": ["items": [["path": "Old/a.txt", "isFolder": false], ["path": "Old/Films", "isFolder": true]]]])
    let moved = try await cloud(server).move([CloudItem(path: "a.txt", isFolder: false), CloudItem(path: "Films", isFolder: true)], to: "Old")
    #expect(moved.map(\.path) == ["Old/a.txt", "Old/Films"])
    #expect(await server.arguments == [["id": id, "paths": ["a.txt", "Films"], "folder": "Old"]])
  }

  @Test func aMoveThatAnswersMoreItemsThanItMovedIsRefused() async {
    let server = Server(["cloud.move": ["items": [["path": "Old/a", "isFolder": false], ["path": "Old/b", "isFolder": false]]]])
    await #expect(throws: ServerLinkError.self) { try await cloud(server).move([CloudItem(path: "a", isFolder: false)], to: "Old") }
  }

  @Test func copiesToAnotherConnectionOfTheServer() async throws {
    let server = Server(["cloud.copy": ["atService": 1, "queued": 3]])
    let outcome = try await cloud(server).copy([CloudItem(path: "Films", isFolder: true)], to: CloudLocation(account: other, path: "Backup/2024"))
    #expect(outcome.atService == 1)
    #expect(outcome.queued == 3)
    #expect(await server.arguments == [["id": id, "paths": ["Films"], "to": ["account": .string(other.uuidString), "path": "Backup/2024"]]])
  }

  @Test func countsThatMakeNoSenseCountAsNothingOrTheMost() async throws {
    let server = Server(["cloud.copy": ["atService": -4, "queued": 9_000_000_000]])
    let outcome = try await cloud(server).copy([CloudItem(path: "a", isFolder: false)], to: CloudLocation(account: account, path: ""))
    #expect(outcome.atService == 0)
    #expect(outcome.queued == CloudWalk.most)
  }

  @Test func asksForALinkThatLastsOnlyWhenALifetimeIsChosen() async throws {
    let server = Server(["cloud.share": ["url": "https://files.example.com/s/abc"]])
    let item = CloudItem(path: "Films/a.mkv", isFolder: false)
    #expect(try await cloud(server).shareLink(for: item, lasting: .day).absoluteString == "https://files.example.com/s/abc")
    _ = try await cloud(server).shareLink(for: item, lasting: nil)
    #expect(await server.arguments == [["id": id, "path": "Films/a.mkv", "lifetime": "day"], ["id": id, "path": "Films/a.mkv"]])
  }

  @Test func onlyWebAddressesAreTakenAsLinks() async {
    for url in ["javascript:alert(1)", "file:///etc/passwd", "https://", "https://example.com/" + String(repeating: "a", count: 9_000)] {
      let server = Server(["cloud.share": ["url": .string(url)]])
      await #expect(throws: ServerLinkError.self) { try await cloud(server).shareLink(for: CloudItem(path: "a", isFolder: false), lasting: nil) }
    }
  }

  @Test func searchesForWhatsTypedWithoutTheSpacesAround() async throws {
    let server = Server(["cloud.search": ["items": [["path": "Films/Sintel.mkv", "isFolder": false, "size": 5]]]])
    let found = try await cloud(server).search("  Sintel \n", in: "Films")
    #expect(found.map(\.path) == ["Films/Sintel.mkv"])
    #expect(try await cloud(server).search("   ", in: "Films").isEmpty)
    // Nothing to search for asks nothing.
    #expect(await server.arguments == [["id": id, "path": "Films", "text": "Sintel"]])
  }

  @Test func moreResultsThanASearchFindsAreRefused() async {
    let many = JSONValue.array((0...CloudSearch.most).map { ["path": .string("f\($0)"), "isFolder": false] })
    let server = Server(["cloud.search": ["items": many]])
    await #expect(throws: ServerLinkError.self) { try await cloud(server).search("f", in: "") }
  }

  @Test func theFreeSpaceIsSaidInThisDevicesWords() async throws {
    let server = Server(["cloud.space": ["total": 2_000_000_000_000, "used": 500_000_000_000, "summary": "Words of the server's language"]])
    let space = try await cloud(server).space()
    #expect(space == CloudSpace(total: 2_000_000_000_000, used: 500_000_000_000))
    #expect(space.free == 1_500_000_000_000)
    #expect(space.summary == CloudSpace(total: 2_000_000_000_000, used: 500_000_000_000).summary)
    #expect(await server.arguments == [["id": id]])
    #expect(ServerCloud.space(in: ["total": -5, "available": "lots"]) == CloudSpace(total: 0))
  }

  @Test func readsWhatAServiceCanDoAndLeavesOutWhatItDoesntKnow() async throws {
    let server = Server([
      "cloud.capabilities": [
        "capabilities": ["rename", "move", "share", "search", "space", "teleport"],
        "linkLifetimes": [["id": "day", "title": "Un jour"], ["id": "day", "title": "Again"], ["id": "forever"], ["id": "week"]],
      ]
    ])
    let abilities = try await cloud(server).abilities()
    #expect(abilities.capabilities == [.rename, .move, .share, .search, .space])
    #expect(abilities.linkLifetimes == [.day, .week])
    #expect(await server.arguments == [["id": id]])
  }

  @Test func onlyWhatTheRightsAllowIsOffered() {
    let everything = ServerCloud.Abilities(capabilities: [.rename, .move, .copy, .share, .shareFolders, .space, .search, .trash], linkLifetimes: [.hour, .week])
    func rights(_ right: RemoteRight) -> (String) -> Bool { { method in RemoteMethods.all[method].map { $0.right <= right } ?? false } }
    #expect(everything.allowed(by: rights(.manage)) == everything)
    // Looking into a connection is controlling; changing what's in it is managing.
    #expect(everything.allowed(by: rights(.control)) == ServerCloud.Abilities(capabilities: [.space, .search, .trash], linkLifetimes: []))
    #expect(everything.allowed(by: rights(.add)).capabilities == [.trash])
  }

  @Test func aFolderInTheServersCloudGoesAsTheBridgeReadsIt() {
    var options = RemoteAddOptions()
    ServerAddDraft.Place.cloud(CloudLocation(account: account, path: "Films/New")).apply(to: &options, folder: "/srv/ignored")
    #expect(options.place == .cloud(account: account, path: "Films/New"))
    #expect(options.category == .automatic)

    var typed = RemoteAddOptions()
    ServerAddDraft.Place.folder.apply(to: &typed, folder: "  /srv/films \n")
    #expect(typed.place == .folder("/srv/films"))

    var category = RemoteAddOptions()
    ServerAddDraft.Place.category("tv").apply(to: &category, folder: "/srv/films")
    #expect(category.place == .usual)
    #expect(category.category == .category("tv"))
    #expect(ServerAddDraft.Place.cloud(CloudLocation(account: account, path: "Films")).cloudPath == "Films")
    #expect(ServerAddDraft.Place.usual.cloudPath == "")
  }

  /// A server's connection that encrypts its files says so and no more, and the service isn't offered to fetch a file into it:
  /// it would keep what it loaded as it is, so the server sends such a file through itself (WebDownloadStore+Places.swift).
  @Test func aServersEncryptedConnectionIsntOfferedForTheServiceToFetch() throws {
    let state = try RemoteStates.cloud([
      "accounts": [
        ["id": .string(account.uuidString), "provider": "azure", "name": "Films", "encryption": ["names": "standard", "hasSalt": true]],
        ["id": .string(other.uuidString), "provider": "azure", "name": "Music"],
      ]
    ])
    let mirrored = state.accounts.compactMap(ServerMirror.account)
    #expect(mirrored.map(\.isEncrypted) == [true, false])
    #expect(mirrored.allSatisfy { $0.encryption == nil })
    let store = CloudStore(url: FileManager.default.temporaryDirectory.appending(path: "Server \(UUID().uuidString).vault"), isServers: true)
    store.show(server: mirrored)
    #expect(store.fetchingService(for: .cloud(CloudLocation(account: account, path: "Films"))) == nil)
    #expect(store.fetchingService(for: .cloud(CloudLocation(account: other, path: ""))) == .azure)
  }
}
