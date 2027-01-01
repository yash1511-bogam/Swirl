import Foundation
import Testing
@testable import Swirl

/// What the Share sheet hands to the app (SharedInbox.swift), and what the extensions read in the shared folder: only parcels that
/// are whole, films while a parcel still names them, no file larger than it may be, and only servers that can take what's shared.
@Suite struct SharedInboxTests {
  /// A folder of its own for each test, with the shared folder's parts, so that the app these run in never takes what's here.
  private let root = FileManager.default.temporaryDirectory.appending(path: "SharedInboxTests-\(UUID().uuidString)", directoryHint: .isDirectory)

  private func write(_ data: Data, named name: String) throws {
    let inbox = SharedInbox.inbox(in: root)
    try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
    try data.write(to: inbox.appending(path: name))
  }

  private func write(_ parcel: SharedInbox.Parcel, named name: String) throws { try write(try JSONEncoder().encode(parcel), named: name) }

  private func link(_ parcel: SharedInbox.Parcel) -> String? {
    if case .link(let link) = parcel.item { return link }
    return nil
  }

  private func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

  private func server(_ rights: String, hasEnded: Bool = false) -> SharedServers.Server {
    SharedServers.Server(id: String(repeating: "ab", count: 32), name: "NAS", rights: rights, isConnected: true, hasEnded: hasEnded)
  }

  @Test func halfWrittenParcelsWaitUntilTheyAreWhole() throws {
    defer { try? FileManager.default.removeItem(at: root) }
    try write(SharedInbox.Parcel(item: .link("magnet:?xt=urn:btih:second"), target: "device"), named: "2-second")
    try write(SharedInbox.Parcel(item: .link("magnet:?xt=urn:btih:first")), named: "1-first")
    // What an extension is still writing has a hidden name until it's whole.
    try write(SharedInbox.Parcel(item: .link("magnet:?xt=urn:btih:half")), named: ".3-half")

    let taken = SharedInbox.take(in: root)
    #expect(taken.map { link($0) } == ["magnet:?xt=urn:btih:first", "magnet:?xt=urn:btih:second"])
    #expect(taken.map(\.target) == [nil, "device"])
    let inbox = SharedInbox.inbox(in: root)
    #expect(exists(inbox.appending(path: ".3-half")))
    #expect(!exists(inbox.appending(path: "1-first")))
    #expect(!exists(inbox.appending(path: "2-second")))
    // Once it's whole, the next look takes it.
    try FileManager.default.moveItem(at: inbox.appending(path: ".3-half"), to: inbox.appending(path: "3-half"))
    #expect(SharedInbox.take(in: root).map { link($0) } == ["magnet:?xt=urn:btih:half"])
  }

  @Test func damagedParcelsAreDroppedAndOlderOnesStillRead() throws {
    defer { try? FileManager.default.removeItem(at: root) }
    try write(Data("{\"item\":".utf8), named: "1-damaged")
    // An earlier version's extension wrote the item alone, which goes where Swirl shows.
    try write(try JSONEncoder().encode(SharedInbox.Item.link("magnet:?xt=urn:btih:older")), named: "2-older")

    let taken = SharedInbox.take(in: root)
    #expect(taken.map { link($0) } == ["magnet:?xt=urn:btih:older"])
    #expect(taken.first?.target == nil)
    #expect(!exists(SharedInbox.inbox(in: root).appending(path: "1-damaged")))
    #expect(SharedInbox.take(in: root).isEmpty)
  }

  @Test func filmsStayWhileAParcelNamesThem() throws {
    defer { try? FileManager.default.removeItem(at: root) }
    let films = SharedInbox.films(in: root), manager = FileManager.default
    let longAgo = Date(timeIntervalSinceNow: -3 * 86_400)
    for name in ["named", "forgotten", "new"] {
      let folder = films.appending(path: name, directoryHint: .isDirectory)
      try manager.createDirectory(at: folder, withIntermediateDirectories: true)
      try Data("film".utf8).write(to: folder.appending(path: "Film.mov"))
      // After the film is in it, which changes the folder's date.
      if name != "new" { try manager.setAttributes([.modificationDate: longAgo], ofItemAtPath: folder.path) }
    }
    try write(SharedInbox.Parcel(item: .file(folder: "named", name: "Film.mov")), named: "1-film")

    let taken = SharedInbox.take(in: root)
    #expect(taken.count == 1)
    if case .file(let folder, let name) = taken.first?.item {
      #expect(folder == "named")
      #expect(name == "Film.mov")
    } else {
      Issue.record("The film's parcel wasn't taken")
    }
    // A parcel names it, however long the app wasn't opened.
    #expect(exists(films.appending(path: "named").appending(path: "Film.mov")))
    // Left behind by a Share sheet that was closed, a day ago and more.
    #expect(!exists(films.appending(path: "forgotten")))
    // Maybe still being copied.
    #expect(exists(films.appending(path: "new")))
  }

  @Test func aFileLargerThanItMayBeIsNotRead() throws {
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let file = root.appending(path: "Servers.json")
    try Data(repeating: 7, count: 100).write(to: file)
    #expect(SharedFolder.data(at: file, limit: 100) == Data(repeating: 7, count: 100))
    #expect(SharedFolder.data(at: file, limit: 99) == nil)
    #expect(SharedFolder.data(at: root.appending(path: "Missing.json"), limit: 100) == nil)
  }

  @Test func onlyServersThatTakeItAreOffered() {
    #expect(server("add").takesShared)
    #expect(server("manage").takesShared)
    // One that may only look can't add, and one that ended the pairing won't connect again to take it.
    #expect(!server("look").takesShared)
    #expect(!server("manage", hasEnded: true).takesShared)
    var list = SharedServers()
    list.servers = [server("control"), server("look"), server("add", hasEnded: true)]
    #expect(list.servers.filter(\.takesShared).count == 1)
  }

  @Test func onlyTorrentsAndMagnetLinksGoToAServer() {
    #expect(SharedInbox.canGoToServer(.torrent(Data("d4:infod4:name1:aee".utf8), name: "a.torrent")))
    #expect(SharedInbox.canGoToServer(.link("MAGNET:?xt=urn:btih:abc")))
    #expect(!SharedInbox.canGoToServer(.link("https://example.org/a.torrent")))
    #expect(!SharedInbox.canGoToServer(.file(folder: "a", name: "Film.mov")))
    #expect(!SharedInbox.canGoToServer(.download("https://example.org/file.zip", page: nil)))
  }

  @Test func theAppTakesOrdersOnlyWhileItSaysSo() {
    var list = SharedServers()
    list.isRunning = true
    let written = list.updated
    #expect(list.takesOrders(at: written + 119))
    #expect(!list.takesOrders(at: written + 121))
    list.isRunning = false
    #expect(!list.takesOrders(at: written))
  }
}
