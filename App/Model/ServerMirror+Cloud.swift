import CloudStorage
import Foundation
import Observation
import RemoteKit
import RemoteModel

/// One of a paired server's cloud connections as the server's own methods reach it (`Engine+CloudManage.swift` in the Android
/// bridge): renaming, moving, copying, links, searching and the free space, with the arguments the bridge reads, and its
/// answers checked before they're used. `ServerDrive` asks through the connection to the server; tests answer instead of one.
struct ServerCloud: Sendable {
  typealias Call = @Sendable (_ method: String, _ arguments: JSONValue) async throws -> JSONValue

  /// What a connection's service can do there besides listing, deleting and playing, and how long its links can last.
  struct Abilities: Sendable, Hashable {
    var capabilities: CloudCapabilities = []
    var linkLifetimes: [CloudLinkLifetime] = []

    /// The method that each one needs, whose rights are RemoteKit's (Rights.swift).
    static let methods: [(capability: CloudCapabilities, method: String)] = [
      (.rename, "cloud.rename"), (.move, "cloud.move"), (.copy, "cloud.copy"), (.share, "cloud.share"), (.shareFolders, "cloud.share"),
      (.space, "cloud.space"), (.search, "cloud.search"),
    ]

    /// What of it this device's rights there allow: looking into a connection needs `control`, changing what's in it `manage`.
    func allowed(by allows: (String) -> Bool) -> Abilities {
      var kept = capabilities
      for (capability, method) in Self.methods where !allows(method) { kept.remove(capability) }
      return Abilities(capabilities: kept, linkLifetimes: kept.contains(.share) ? linkLifetimes : [])
    }
  }

  let account: UUID
  let call: Call

  func abilities() async throws -> Abilities { Self.abilities(in: try await call("cloud.capabilities", ["id": id])) }

  func rename(_ item: CloudItem, to name: String) async throws -> CloudItem {
    try Self.item(in: try await call("cloud.rename", ["id": id, "path": .string(item.path), "name": .string(name)]))
  }

  /// - Returns: The items where they are now.
  func move(_ items: [CloudItem], to folder: String) async throws -> [CloudItem] {
    let answer = try await call("cloud.move", ["id": id, "paths": paths(items), "folder": .string(folder)])
    return try Self.items(in: answer["items"], most: items.count)
  }

  /// To a folder of any of the server's connections: at the service where it can, and otherwise through the server, as its
  /// uploads. Nothing that's there is replaced.
  /// - Returns: How many were copied at the service, and how many files go through the server.
  func copy(_ items: [CloudItem], to place: CloudLocation) async throws -> (atService: Int, queued: Int) {
    let answer = try await call(
      "cloud.copy", ["id": id, "paths": paths(items), "to": ["account": .string(place.account.uuidString), "path": .string(place.path)]])
    return (Self.count(answer["atService"]), Self.count(answer["queued"]))
  }

  func space() async throws -> CloudSpace { Self.space(in: try await call("cloud.space", ["id": id])) }

  /// - Parameter lifetime: One of `linkLifetimes`, or nil for the link the service makes.
  func shareLink(for item: CloudItem, lasting lifetime: CloudLinkLifetime?) async throws -> URL {
    var arguments: [String: JSONValue] = ["id": id, "path": .string(item.path)]
    if let lifetime { arguments["lifetime"] = .string(lifetime.rawValue) }
    return try Self.link(in: try await call("cloud.share", .object(arguments)))
  }

  func search(_ text: String, in folder: String) async throws -> [CloudItem] {
    guard let text = CloudSearch.query(text) else { return [] }
    let answer = try await call("cloud.search", ["id": id, "path": .string(folder), "text": .string(text)])
    return try Self.items(in: answer["items"], most: CloudSearch.most)
  }

  private var id: JSONValue { .string(account.uuidString) }
  private func paths(_ items: [CloudItem]) -> JSONValue { .array(items.map { .string($0.path) }) }

  // MARK: Reading the answers

  /// Names this version doesn't know are left out, and so are lifetimes it doesn't know, which it names in its own words.
  static func abilities(in answer: JSONValue) -> Abilities {
    let names = (answer["capabilities"]?.arrayValue ?? []).prefix(64).compactMap(\.stringValue)
    var lifetimes: [CloudLinkLifetime] = []
    for value in (answer["linkLifetimes"]?.arrayValue ?? []).prefix(16) {
      guard let lifetime = value["id"]?.stringValue.flatMap(CloudLinkLifetime.init(rawValue:)), !lifetimes.contains(lifetime) else { continue }
      lifetimes.append(lifetime)
    }
    return Abilities(capabilities: CloudCapabilities(names: names), linkLifetimes: lifetimes)
  }

  static func item(in answer: JSONValue) throws -> CloudItem {
    guard let item = try items(in: .array([answer]), most: 1).first else { throw ServerLinkError.unreadable }
    return item
  }

  /// One that can't be read is left out, and a list longer than the method can answer is refused whole.
  static func items(in value: JSONValue?, most: Int) throws -> [CloudItem] {
    do { return try RemoteStates.list(value, as: CloudItem.self, limit: most, at: "items").values } catch { throw ServerLinkError.unreadable }
  }

  /// The numbers only: what they say is put into words on this device, in its own language.
  static func space(in answer: JSONValue) -> CloudSpace {
    func bytes(_ name: String) -> Int64? {
      switch answer[name] {
      case .integer(let count)?: count
      case .double(let count)? where count.isFinite && abs(count) < 9e18: Int64(count)
      default: nil
      }
    }
    return CloudSpace(total: bytes("total"), used: bytes("used"), available: bytes("available"))
  }

  /// A web address of a sensible length, and nothing else.
  static func link(in answer: JSONValue) throws -> URL {
    guard let text = answer["url"]?.stringValue, text.utf8.count <= 8_192, let url = URL(string: text), ["http", "https"].contains(url.scheme?.lowercased()),
      !(url.host() ?? "").isEmpty
    else { throw ServerLinkError.unreadable }
    return url
  }

  private static func count(_ value: JSONValue?) -> Int { min(max(value?.intValue ?? 0, 0), CloudWalk.most) }
}

extension ServerCloud {
  /// Through this device's connection to the server.
  init(link: ServerLink, account: UUID) {
    self.init(account: account) { [link] method, arguments in try await link.call(method, arguments) }
  }
}

/// What each of a shown server's connections can do, as the server says it (`cloud.capabilities`), asked once for each. The
/// screens read it through `ServerMirror.drive`, so they offer more once the answer is there, and only what the rights allow.
@Observable
@MainActor
final class ServerCloudAbilities {
  private var known: [UUID: ServerCloud.Abilities] = [:]
  @ObservationIgnored private let link: ServerLink
  @ObservationIgnored private var asking: Set<UUID> = []
  /// When asking failed, so that a server that can't answer now isn't asked again each time a screen looks.
  @ObservationIgnored private var failed: [UUID: Date] = [:]

  init(link: ServerLink) { self.link = link }

  /// What this device can do with the connection: what its service can, as far as the rights there allow. Nothing while
  /// that isn't known yet.
  func of(_ account: UUID) -> ServerCloud.Abilities {
    guard let abilities = known[account] else {
      ask(account)
      return ServerCloud.Abilities()
    }
    return abilities.allowed { link.allows($0) }
  }

  /// The server's connections now: new ones are asked about at once, and those it doesn't have any more are forgotten.
  func take(_ accounts: [UUID]) {
    let current = Set(accounts)
    if known.keys.contains(where: { !current.contains($0) }) { known = known.filter { current.contains($0.key) } }
    failed = failed.filter { current.contains($0.key) }
    for account in accounts { ask(account) }
  }

  private func ask(_ account: UUID) {
    guard known[account] == nil, !asking.contains(account), link.allows("cloud.capabilities") else { return }
    if let last = failed[account], Date().timeIntervalSince(last) < 15 { return }
    asking.insert(account)
    let calls = ServerCloud(link: link, account: account)
    Task { [weak self] in
      let answer: ServerCloud.Abilities?
      do { answer = try await calls.abilities() } catch RemoteError.unknownMethod(_) {
        // An older server, which can't do any of it from afar: it isn't asked again.
        answer = ServerCloud.Abilities()
      } catch {
        answer = nil
      }
      guard let self else { return }
      asking.remove(account)
      if let answer { known[account] = answer } else { failed[account] = Date() }
    }
  }
}

/// What a server's connection does besides listing, folders, deleting and playing (ServerMirror.swift): the server does it, and
/// says what its service can do, which `ServerMirror.drive` gives each drive as far as this device's rights allow.
extension ServerDrive {
  var calls: ServerCloud { ServerCloud(link: link, account: account) }

  var capabilities: CloudCapabilities { abilities.capabilities }
  var linkLifetimes: [CloudLinkLifetime] { abilities.linkLifetimes }

  func rename(_ item: CloudItem, to name: String) async throws -> CloudItem { try await calls.rename(item, to: name) }

  func move(_ item: CloudItem, to folder: String) async throws -> CloudItem {
    guard let moved = try await calls.move([item], to: folder).first else { throw ServerLinkError.unreadable }
    return moved
  }

  /// Within this connection. Where its service can't copy by itself, the server copies through itself, and the copy arrives
  /// with its uploads.
  func copy(_ item: CloudItem, to folder: String) async throws -> CloudItem {
    _ = try await calls.copy([item], to: CloudLocation(account: account, path: folder))
    let path = CloudPath.join(folder, item.name)
    return (try? await list(folder))?.first { $0.path == path } ?? CloudItem(path: path, isFolder: item.isFolder, size: item.size, modified: item.modified)
  }

  func space() async throws -> CloudSpace { try await calls.space() }
  func shareLink(for item: CloudItem) async throws -> URL { try await calls.shareLink(for: item, lasting: nil) }
  func shareLink(for item: CloudItem, lasting lifetime: CloudLinkLifetime) async throws -> URL { try await calls.shareLink(for: item, lasting: lifetime) }
  func search(_ text: String, in folder: String) async throws -> [CloudItem] { try await calls.search(text, in: folder) }
}

extension ServerMirror {
  /// Copies files and folders of one of the server's connections to a folder of one of them (`CloudUploads.copy`): at the service
  /// where it can, and otherwise through the server, as uploads that its list shows.
  func copyInCloud(_ items: [CloudItem], from account: UUID, to place: CloudLocation) async throws -> CloudUploads.CopyOutcome {
    guard cloud.account(account) != nil, cloud.account(place.account) != nil else { throw CloudError.connectionRemoved }
    let copied = try await ServerCloud(link: link, account: account).copy(items, to: place)
    return CloudUploads.CopyOutcome(atService: copied.atService, queued: copied.queued)
  }
}

extension CloudStore {
  /// Whether a folder of these connections can be chosen as a place for new transfers: always on this device, and on a server
  /// with the right to browse its cloud, which is `control`.
  var canChooseFolders: Bool { server?.link.allows("cloud.list") ?? true }

  /// Whether files can be copied between these connections: on a server, that changes what's in them, which needs `manage`.
  var canCopyFiles: Bool { server?.link.allows("cloud.copy") ?? true }

  /// Why the server's cloud isn't offered as a place, while it has connections that this device can't browse.
  var folderNote: String? { canChooseFolders || places.isEmpty ? nil : Self.browsingNote }

  static var browsingNote: String { String(localized: "Folders in the server’s cloud can only be chosen with the right to control transfers there.") }
}
