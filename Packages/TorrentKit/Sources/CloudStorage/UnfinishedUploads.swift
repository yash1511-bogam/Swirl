#if os(Android) || os(Linux)
import Crypto
#else
import CryptoKit
#endif
import Foundation
import Synchronization

/// An upload in parts that was begun at a service and never put together or cancelled there. Services keep its parts until
/// it's removed, or until they drop it by themselves after a while, and some charge for them meanwhile: S3 keeps them for
/// good, Azure for a week.
public struct UnfinishedUpload: Sendable, Hashable, Identifiable {
  public enum Kind: String, Codable, Sendable { case s3, azure, webdav }

  /// What one look found.
  public struct Found: Sendable {
    public var uploads: [UnfinishedUpload]
    /// Whether that's all of them. A service with very many only shows the first ones.
    public var isComplete: Bool
  }

  /// Stays the same between looks, and says nothing of what's needed to remove it.
  public let id: String
  public let kind: Kind
  /// Where the file was going, from the connection's top folder, as the service knows it.
  public let path: String
  /// The same as the person knows it: in an encrypted connection the decrypted path, where its passwords decrypt it.
  public internal(set) var shownPath: String
  public var name: String { CloudPath.name(shownPath) }
  public let started: Date?
  /// How many bytes the service keeps of it, where it says. Of very large ones, at least that many.
  public internal(set) var stored: Int64?
  public internal(set) var isAtLeast = false
  /// When the service drops it by itself, where it says.
  public internal(set) var expires: Date?
  /// Swirl began it. One that's only found at the service may be another app's, which may still be on its way.
  public internal(set) var isSwirls: Bool
  /// What the service needs to remove it. Some are addresses that let anyone add to the upload, so it never leaves the engine.
  let token: String

  init(kind: Kind, token: String, path: String, started: Date? = nil, stored: Int64? = nil, expires: Date? = nil, isSwirls: Bool = false) {
    self.kind = kind
    self.token = token
    self.path = path
    shownPath = path
    self.started = started
    self.stored = stored
    self.expires = expires
    self.isSwirls = isSwirls
    id = kind.rawValue + "-" + Data(SHA256.hash(data: Data((token + "\n" + path).utf8)).prefix(12)).hexString
  }

  /// The most that one look lists, the pages of a service's list it reads, and of how many it asks how large they are.
  static let most = 1_000
  static let pages = 20
  static let sized = 100

  /// What a service says about an upload, as long as it's something that can be used.
  static func isUsable(_ text: String) -> Bool { !text.isEmpty && text.utf8.count <= 2_048 && !text.unicodeScalars.contains { $0.value < 32 } }

  /// Times as services write them, with or without fractions of a second.
  static func date(_ text: String) -> Date? {
    (try? Date(text, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true))) ?? (try? Date(text, strategy: .iso8601))
  }
}

/// A service that keeps unfinished uploads, which Swirl can find and remove.
protocol TidyingDrive: CloudDrive {
  /// The connection whose uploads Swirl noted (`UploadLedger`).
  var owner: UUID { get }
  /// What the service itself lists.
  func listUnfinished() async throws -> UnfinishedUpload.Found
  /// Removes it with everything it kept. One that's gone already throws `CloudError.notFound`, or nothing.
  func discard(_ upload: UnfinishedUpload) async throws
}

extension CloudDrive {
  /// Whether this service keeps unfinished uploads that Swirl can find and remove. On SFTP and FTP servers they're files
  /// that end in ".part", which the browser shows.
  public var keepsUnfinishedUploads: Bool { tidying != nil }

  /// The service's own drive, also below an encrypted connection (`CryptDrive`), whose uploads are its inner drive's.
  private var tidying: (any TidyingDrive)? {
    let drive: any CloudDrive = (self as? CryptDrive)?.inner ?? self
    return drive as? any TidyingDrive
  }

  /// What Swirl's own notes say was begun here and never finished, without asking the service. Those on their way now aren't.
  public var rememberedUploads: [UnfinishedUpload] {
    guard let drive = tidying else { return [] }
    let uploads = UploadLedger.shared.entries(of: drive.owner).map(UnfinishedUpload.init(note:))
    return (self as? CryptDrive)?.shown(uploads) ?? uploads
  }

  /// Asks the service what it keeps of uploads that were begun and never finished, and adds what Swirl's own notes know.
  /// Those on their way now aren't among them. The oldest come first.
  public func unfinishedUploads() async throws -> UnfinishedUpload.Found {
    guard let drive = tidying else { return .init(uploads: [], isComplete: true) }
    var found = try await drive.findUnfinished()
    if let crypt = self as? CryptDrive {
      // The keys are made first, so that the names can be decrypted.
      _ = try? await crypt.cipher()
      found.uploads = crypt.shown(found.uploads)
    }
    return found
  }

  /// Removes an unfinished upload with what the service kept of it. One that Swirl was going to continue starts again
  /// from its beginning then.
  /// - Throws: `CloudError.busy` for one that's on its way right now.
  public func remove(_ upload: UnfinishedUpload) async throws {
    guard let drive = tidying else { return }
    guard !UploadLedger.shared.isActive(upload.token) else { throw CloudError.busy }
    do { try await drive.discard(upload) } catch CloudError.notFound {}
    UploadLedger.shared.closed(upload.token)
  }
}

extension TidyingDrive {
  func findUnfinished() async throws -> UnfinishedUpload.Found {
    let ledger = UploadLedger.shared
    let notes = ledger.entries(of: owner)
    let known = Set(notes.map(\.token))
    let listed = try await listUnfinished()
    var found: [UnfinishedUpload] = []
    for var upload in listed.uploads where !ledger.isActive(upload.token) {
      upload.isSwirls = known.contains(upload.token)
      if let note = notes.first(where: { $0.token == upload.token }) { found.append(upload.dated(note.started)) } else { found.append(upload) }
    }
    let listedTokens = Set(listed.uploads.map(\.token))
    for note in notes where !listedTokens.contains(note.token) {
      // All of what the service keeps was listed, so it was put together or removed some other way, or the service dropped it.
      if listed.isComplete { ledger.closed(note.token) } else { found.append(UnfinishedUpload(note: note)) }
    }
    found.sort { ($0.started ?? .distantFuture, $0.path) < ($1.started ?? .distantFuture, $1.path) }
    return .init(uploads: found, isComplete: listed.isComplete)
  }
}

extension UnfinishedUpload {
  init(note: UploadLedger.Entry) {
    self.init(kind: note.kind, token: note.token, path: note.path, started: note.started, isSwirls: true)
  }

  /// With the time Swirl began it, for services that don't say.
  func dated(_ date: Date) -> UnfinishedUpload {
    guard started == nil else { return self }
    var copy = UnfinishedUpload(kind: kind, token: token, path: path, started: date, stored: stored, expires: expires, isSwirls: isSwirls)
    copy.isAtLeast = isAtLeast
    return copy
  }
}

/// Swirl's own notes of the uploads in parts it began at services, from the first part until they're put together or
/// removed. They're how it knows which of the uploads the services list are its own. Some of the notes are addresses that
/// let anyone add to an upload, so they're only ever written encrypted (`SecretFile`).
final class UploadLedger: Sendable {
  static let shared = UploadLedger()
  /// The most it keeps. The oldest go first: services drop unfinished uploads by themselves after a while.
  static let most = 1_000

  struct Tag: Sendable, Hashable {
    var owner: UUID
    var kind: UnfinishedUpload.Kind
  }

  struct Entry: Codable, Sendable, Hashable {
    var owner: UUID
    var kind: UnfinishedUpload.Kind
    var path: String
    var token: String
    var started: Date
  }

  /// A note as the file has it. One that an earlier version made for a service this one doesn't work with (`RetiredService`)
  /// reads as nothing, so that the others still open, and is left out when the notes are written next.
  struct Saved: Codable {
    var entry: Entry?

    init(_ entry: Entry) { self.entry = entry }

    init(from decoder: any Decoder) throws {
      let kind = try decoder.container(keyedBy: Key.self).decode(String.self, forKey: .kind)
      if UnfinishedUpload.Kind(rawValue: kind) == nil, RetiredService.kinds.contains(kind) {
        entry = nil
      } else {
        entry = try Entry(from: decoder)
      }
    }

    func encode(to encoder: any Encoder) throws { try entry.encode(to: encoder) }

    private enum Key: String, CodingKey { case kind }
  }

  private struct State {
    var entries: [String: Entry] = [:]
    /// Those that a writer of this process is sending now.
    var active: Set<String> = []
    var file: SecretFile<[Saved]>?
    /// Nothing is saved over a file that couldn't be read, so that its notes aren't lost.
    var isLoaded = true
    var version = 0
  }

  private let state = Mutex(State())
  private let queue = DispatchQueue(label: "Swirl.cloud-ledger", qos: .utility)

  /// Keeps the notes in this file from now on, with those it has from before. Without one, they're only kept in memory.
  func use(_ url: URL?) {
    let file = url.map { SecretFile<[Saved]>(url: $0) }
    state.withLock { state in
      state.file = file
      state.isLoaded = file == nil
    }
    guard let file else { return }
    queue.async { [self] in
      let saved: [Entry]
      do { saved = (try file.load() ?? []).compactMap(\.entry) } catch { return }
      state.withLock { state in
        for entry in saved where state.entries[entry.token] == nil { state.entries[entry.token] = entry }
        state.isLoaded = true
        trim(&state)
      }
      save()
    }
  }

  /// A writer began an upload, or goes on with one.
  func opened(_ tag: Tag, token: String, path: String) {
    guard !token.isEmpty else { return }
    let isNew = state.withLock { state in
      state.active.insert(token)
      guard state.entries[token] == nil else { return false }
      state.entries[token] = Entry(owner: tag.owner, kind: tag.kind, path: path, token: token, started: .now)
      trim(&state)
      return true
    }
    if isNew { save() }
  }

  /// No writer sends it now, but it may be continued another time.
  func idle(_ token: String) { _ = state.withLock { $0.active.remove(token) } }

  /// Put together or removed: nothing of it is left at the service.
  func closed(_ token: String) {
    let wasThere = state.withLock { state in
      state.active.remove(token)
      return state.entries.removeValue(forKey: token) != nil
    }
    if wasThere { save() }
  }

  func isActive(_ token: String) -> Bool { state.withLock { $0.active.contains(token) } }

  /// The notes of one connection that no writer sends now, the oldest first.
  func entries(of owner: UUID) -> [Entry] {
    state.withLock { state in state.entries.values.filter { $0.owner == owner && !state.active.contains($0.token) } }.sorted { $0.started < $1.started }
  }

  private func trim(_ state: inout State) {
    guard state.entries.count > Self.most else { return }
    let oldest = state.entries.values.filter { !state.active.contains($0.token) }.sorted { $0.started < $1.started }.prefix(state.entries.count - Self.most)
    for entry in oldest { state.entries[entry.token] = nil }
  }

  /// Writes the notes in the background. Only the newest version is written, if several wait.
  private func save() {
    let (file, entries, version) = state.withLock { state -> (SecretFile<[Saved]>?, [Entry], Int) in
      state.version += 1
      return (state.isLoaded ? state.file : nil, Array(state.entries.values), state.version)
    }
    guard let file else { return }
    queue.async { [self] in
      guard state.withLock({ $0.version == version }) else { return }
      if entries.isEmpty { try? file.delete() } else { try? file.save(entries.map { Saved($0) }) }
    }
  }
}

/// Where the apps tell where Swirl's notes of its unfinished uploads are kept.
public enum UnfinishedUploadNotes {
  /// Keeps them in this encrypted file from now on. Done once, when the app starts.
  public static func use(_ url: URL) { UploadLedger.shared.use(url) }
}

// MARK: The services

extension S3Drive: TidyingDrive {
  func listUnfinished() async throws -> UnfinishedUpload.Found {
    var uploads: [UnfinishedUpload] = []
    var seen = Set<String>()
    var marker: (key: String, id: String)?
    var isComplete = false
    for _ in 0..<UnfinishedUpload.pages {
      var query = ["uploads": ""]
      if let marker {
        query["key-marker"] = marker.key
        query["upload-id-marker"] = marker.id
      }
      let answer = try await send("GET", key: "", query: query)
      guard let page = XMLElement.parse(answer.data) else { throw CloudError.busy }
      for upload in page.all("Upload") where uploads.count < UnfinishedUpload.most {
        guard let key = upload.text("Key"), let id = upload.text("UploadId"), UnfinishedUpload.isUsable(key), UnfinishedUpload.isUsable(id), seen.insert(id).inserted
        else { continue }
        uploads.append(UnfinishedUpload(kind: .s3, token: id, path: key, started: upload.text("Initiated").flatMap(UnfinishedUpload.date)))
      }
      guard page.text("IsTruncated") == "true" else {
        isComplete = true
        break
      }
      let next = (key: page.text("NextKeyMarker") ?? "", id: page.text("NextUploadIdMarker") ?? "")
      // A service that answers with the same place again would never get to the end.
      guard uploads.count < UnfinishedUpload.most, !next.key.isEmpty, next.key != marker?.key || next.id != marker?.id else { break }
      marker = next
    }
    // How much the oldest ones keep, which are the likeliest to be forgotten.
    uploads.sort { ($0.started ?? .distantFuture, $0.path) < ($1.started ?? .distantFuture, $1.path) }
    let sizes = await withTaskGroup(of: (Int, (Int64, Bool)?).self) { group in
      var sizes: [Int: (Int64, Bool)] = [:]
      var index = 0
      let count = min(uploads.count, UnfinishedUpload.sized)
      while index < min(count, 4) {
        let upload = uploads[index], at = index
        group.addTask { (at, await self.stored(upload)) }
        index += 1
      }
      while let (at, size) = await group.next() {
        sizes[at] = size
        if index < count {
          let upload = uploads[index], next = index
          group.addTask { (next, await self.stored(upload)) }
          index += 1
        }
      }
      return sizes
    }
    for (index, size) in sizes {
      uploads[index].stored = size.0
      uploads[index].isAtLeast = size.1
    }
    return .init(uploads: uploads, isComplete: isComplete)
  }

  /// The parts an upload keeps, added up, and whether there are more than were counted.
  private func stored(_ upload: UnfinishedUpload) async -> (Int64, Bool)? {
    var total: Int64 = 0
    var marker: String?
    for _ in 0..<3 {
      var query = ["uploadId": upload.token, "max-parts": "1000"]
      query["part-number-marker"] = marker
      guard let answer = try? await send("GET", key: upload.path, query: query, attempts: 1), let page = XMLElement.parse(answer.data) else { return nil }
      for part in page.all("Part") {
        // S3's parts are 5 GB at most.
        guard let size = part.text("Size").flatMap(Int64.init), (0...(5 << 30)).contains(size) else { continue }
        total += size
      }
      guard page.text("IsTruncated") == "true", let next = page.text("NextPartNumberMarker"), next != marker else { return (total, false) }
      marker = next
    }
    return (total, true)
  }

  func discard(_ upload: UnfinishedUpload) async throws {
    try await send("DELETE", key: upload.path, query: ["uploadId": upload.token])
  }
}

extension AzureDrive: TidyingDrive {
  /// Azure lists the blobs that only have blocks that were never put together when it's asked to, but doesn't mark them. They're the
  /// ones that aren't there without them.
  func listUnfinished() async throws -> UnfinishedUpload.Found {
    let (all, isAllComplete) = try await blobNames(withUncommitted: true)
    let (committed, isCommittedComplete) = try await blobNames(withUncommitted: false)
    // Past the end of a list that stopped early, nothing is known to be put together.
    let last = isCommittedComplete ? nil : committed.max()
    let names = all.subtracting(committed).filter { name in last.map { name <= $0 } ?? true }.sorted()
    var uploads: [UnfinishedUpload] = []
    for name in names.prefix(UnfinishedUpload.sized) {
      let blocks = try? await uncommittedBlocks(of: name)
      // Swirl's own are known by the upload its blocks are named after.
      let token = blocks.flatMap { $0.uploads.count == 1 ? $0.uploads.first : nil }.flatMap { $0.isEmpty ? nil : $0 } ?? name
      uploads.append(UnfinishedUpload(kind: .azure, token: token, path: name, stored: blocks?.size))
    }
    return .init(uploads: uploads, isComplete: isAllComplete && isCommittedComplete && names.count <= UnfinishedUpload.sized)
  }

  /// What the blocks of a blob that were never put together have, and the uploads Swirl named them after.
  private func uncommittedBlocks(of name: String) async throws -> (size: Int64, uploads: Set<String>) {
    let answer = try await send("GET", name, query: ["comp": "blocklist", "blocklisttype": "uncommitted"], attempts: 1)
    guard let list = XMLElement.parse(answer.data) else { throw CloudError.busy }
    var total: Int64 = 0
    var uploads = Set<String>()
    for block in (list["UncommittedBlocks"]?.all("Block") ?? []).prefix(100_000) {
      // Azure's blocks are 4000 MiB at most.
      if let size = block.text("Size").flatMap(Int64.init), (0...(4_000 << 20)).contains(size) { total += size }
      // Swirl names its blocks after its upload, with their number at the end.
      if let id = block.text("Name").flatMap({ Data(base64Encoded: $0) }).map({ String(decoding: $0, as: UTF8.self) }), let dash = id.lastIndex(of: "-") {
        uploads.insert(String(id[..<dash]))
      } else {
        uploads.insert("")
      }
    }
    return (total, uploads)
  }

  private func blobNames(withUncommitted: Bool) async throws -> (Set<String>, Bool) {
    var names = Set<String>()
    var marker: String?
    for _ in 0..<UnfinishedUpload.pages {
      var query = ["restype": "container", "comp": "list", "maxresults": "5000"]
      if withUncommitted { query["include"] = "uncommittedblobs" }
      query["marker"] = marker
      let answer = try await send("GET", "", query: query)
      guard let page = XMLElement.parse(answer.data) else { throw CloudError.busy }
      for blob in page["Blobs"]?.all("Blob") ?? [] { if let name = blob.text("Name"), UnfinishedUpload.isUsable(name) { names.insert(name) } }
      guard let next = page.text("NextMarker"), !next.isEmpty else { return (names, true) }
      guard next != marker else { break }
      marker = next
    }
    return (names, false)
  }

  /// Putting an empty list of blocks together drops those that were never put together. That only makes a blob where there's
  /// none, an empty one, which then goes too, unless something else took its place in the moment between.
  func discard(_ upload: UnfinishedUpload) async throws {
    // Another upload of the same name may be on its way, whose blocks would go too.
    if upload.token != upload.path, !upload.token.isEmpty {
      let blocks: (size: Int64, uploads: Set<String>)
      do { blocks = try await uncommittedBlocks(of: upload.path) } catch CloudError.notFound { return }
      guard !blocks.uploads.isEmpty else { return }
      guard blocks.uploads == [upload.token] else { throw CloudError.busy }
    }
    let made: HTTPClient.Response
    do {
      made = try await send("PUT", upload.path, query: ["comp": "blocklist"], body: Data("<?xml version=\"1.0\" encoding=\"utf-8\"?><BlockList></BlockList>".utf8), isNew: true)
    } catch CloudError.alreadyExists {
      throw CloudError.server(String(localized: "A file with this name is there now, so Azure keeps these parts until it removes them by itself, a week after they were sent."))
    }
    let head = try await send("HEAD", upload.path)
    let tag = made.http.value(forHTTPHeaderField: "ETag")
    guard head.http.value(forHTTPHeaderField: "Content-Length") == "0", tag == nil || head.http.value(forHTTPHeaderField: "ETag") == tag else { return }
    do { try await send("DELETE", upload.path) } catch CloudError.notFound {}
  }
}
