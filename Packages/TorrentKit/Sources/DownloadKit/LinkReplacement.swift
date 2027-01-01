import Foundation
import Synchronization

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Why a new address can't take the place of a download's link. The download stays as it was.
public enum DownloadLinkRefusal: Error, Sendable, Hashable, LocalizedError {
  /// It's finished, so there's nothing left to load.
  case finished
  /// The new address is the one it has.
  case sameLink
  /// The file at the new address has another size.
  case otherSize(new: Int64, old: Int64)
  /// The file at the new address is another one: a checksum, or bytes it sent, differ from this download's.
  case otherFile
  /// Nothing shows that the file at the new address is this one: its server can't send the parts to compare with what's here,
  /// or what's here is in the cloud, where it can't be read back, and the server says nothing else that proves it.
  case cannotTell
  /// It's the same file, but its server proves nothing about it from one request to the next, so the download couldn't go on
  /// where it stopped.
  case cannotContinue
  /// The download changed while the new address was asked, such as by starting over.
  case changedMeanwhile

  public var errorDescription: String? {
    switch self {
    case .finished: String(localized: "This download is finished, so its link can’t be replaced.")
    case .sameLink: String(localized: "That’s the link this download already has.")
    case .otherSize(let new, let old):
      String(localized: "The new link leads to a file of \(DownloadError.size(new)), but this download’s file is \(DownloadError.size(old)). It’s another file.")
    case .otherFile: String(localized: "The new link leads to another file: what it sent differs from what’s already here.")
    case .cannotTell:
      String(localized: "Swirl can’t tell whether the new link has the same file, so the download would have to start over. Add the link as a new download instead.")
    case .cannotContinue:
      String(localized: "The new link’s server can’t prove that its file stays the same, so the download couldn’t go on where it stopped. Add the link as a new download instead.")
    case .changedMeanwhile: String(localized: "The download changed while the new link was checked. Try again.")
    }
  }
}

extension DownloadEngine {
  /// Gives a download a new address for its file, such as one the person got from the website after the link expired and no
  /// new one was found on its page (`renewLink`). The new address is only used once it shows that it has the same file: the
  /// same size, and the same ETag or modification time, a checksum its server sends that matches the expected one, or the same
  /// first and last bytes as those on this device. Then it takes the place of the address that was given, what arrived stays,
  /// and the download waits paused for the caller to let it go on where it stopped. Otherwise nothing changes, and why is
  /// thrown: a `DownloadLinkRefusal`, or what the new address answered as a `DownloadError`.
  /// - Parameters:
  ///   - typedByPerson: Only then may the new address be on this device or in the same network.
  ///   - signIn: What goes to the new address's own site while it's asked, and what the caller keeps for the download from then
  ///     on (`DownloadSignIns`): the download's own where the site is the same, a name and password written into the new
  ///     address, or none. One written into `url` is dropped from it.
  /// - Returns: The download as it is now.
  @discardableResult
  public func replaceLink(_ url: URL, of id: DownloadID, typedByPerson: Bool = false, signIn: DownloadSignIn? = nil) async throws -> DownloadStatus {
    guard let download = downloads[id] else { throw DownloadError.notFound }
    let address = DownloadSignIn.split(url).url
    let scheme = address.scheme?.lowercased() ?? ""
    guard scheme == "http" || scheme == "https" || configuration.sources[scheme] != nil else {
      throw scheme.isEmpty ? DownloadError.notWebAddress : DownloadError.unsupported(scheme: scheme)
    }
    guard !(address.host() ?? "").isEmpty, address.absoluteString.utf8.count <= 8_192 else { throw DownloadError.notWebAddress }
    let shown = await download.status
    if shown.state == .done { throw DownloadLinkRefusal.finished }
    if shown.url == address { throw DownloadLinkRefusal.sameLink }
    // One that runs stops first, as for a pause, so that nothing arrives from the old address while the new one is compared.
    active.remove(id)
    do {
      try await download.replaceLink(with: address, allowsLocal: typedByPerson, signIn: signIn.flatMap { $0.isEmpty ? nil : $0 })
    } catch {
      // One that still runs keeps its turn; one that ran goes on with its old address when it's its turn.
      if await download.isRunning { active.insert(id) }
      await schedule()
      throw error
    }
    await schedule()
    return await download.status
  }
}

extension FileDownload {
  /// How many bytes are compared at the start and at the end of what's here.
  static let comparedBytes: Int64 = 64 << 10

  func replaceLink(with url: URL, allowsLocal: Bool, signIn: DownloadSignIn?) async throws {
    guard !isRemoved, saved.state != .done else { throw DownloadLinkRefusal.finished }
    guard let original = request.mirrors.first else { throw DownloadError.notWebAddress }
    guard original.url != url else { throw DownloadLinkRefusal.sameLink }
    let before = saved.state, wasRunning = runner != nil
    if let runner {
      runner.cancel()
      await runner.value
      self.runner = nil
    }
    // What would start by itself waits while the new address is asked. A paused or failed one doesn't start anyway.
    let holdsBack = wasRunning || before == .queued
    if holdsBack { saved.state = .connecting }
    let during = saved.state
    notice = String(localized: "Checking that the new link has the same file…")
    publish(force: true)
    let proof: LinkProof
    do {
      proof = try await prove(url, allowsLocal: allowsLocal, signIn: signIn)
      // Nothing may have begun or started over meanwhile: what was compared has to be what stays.
      guard runner == nil, !isRemoved, saved.state == during else { throw DownloadLinkRefusal.changedMeanwhile }
    } catch {
      notice = nil
      if !isRemoved, runner == nil, saved.state == during { saved.state = wasRunning ? .queued : before }
      await saveNow()
      publish(force: true)
      throw error
    }
    adopt(url, proof: proof, allowsLocal: allowsLocal)
    // The caller lets it go on, once it has put the sign-in in place, unless everything waits now.
    saved.state = .paused
    notice = nil
    await saveNow()
    publish(force: true)
  }

  /// Asks the new address about its file, and decides whether it's this download's.
  private func prove(_ url: URL, allowsLocal: Bool, signIn: DownloadSignIn?) async throws -> LinkProof {
    // The unfinished file on this device, whose bytes can be compared. One that can't be opened now isn't taken for gone.
    var file: PartFile?
    var keepsFile = false
    if case .folder(let folder) = request.destination, !saved.done.isEmpty, let path = saved.partPath {
      keepsFile = true
      file = part
      if file == nil { file = await offActorQuietly { PartFile.reopen(in: folder, path: path) } ?? nil }
    }
    // What a stream sent stays at its destination only where it can go on there (`prepare`).
    let keepsStream = isStream && saved.name != nil && saved.checkpoint != nil && saved.canContinue && !saved.done.isEmpty
    let facts = LinkComparison.Facts(
      known: saved.size ?? request.size, previous: request.mirrors.first.flatMap { saved.validators[$0.url.absoluteString] }, digests: allDigests,
      hasStrongCheck: hasStrongCheck, hasBytes: keepsStream || keepsFile, readsBytes: file != nil)
    let ranges = file == nil ? [] : LinkComparison.samples(of: saved.done, length: Self.comparedBytes)
    let asking = LinkComparison.Asking(url: url, ranges: ranges.isEmpty ? [0..<1] : ranges, allowsLocal: allowsLocal, signIn: signIn, referrer: request.referrer)
    let scheme = url.scheme?.lowercased() ?? ""
    let answer: LinkComparison.Answer
    if scheme == "http" || scheme == "https" {
      answer = try await LinkComparison.ask(asking, with: context.client)
    } else if let source = context.sources[scheme] {
      answer = try await LinkComparison.ask(asking, source: source, checkedBy: context.client.addresses)
    } else {
      throw DownloadError.unsupported(scheme: scheme)
    }
    // The same stretches of what's here, read away from the actor.
    var here: [Data] = []
    if let file, !ranges.isEmpty, answer.sentParts {
      here = try await offActor { try ranges.map { try file.read(Int($0.upperBound - $0.lowerBound), at: $0.lowerBound) } }
    }
    return try LinkComparison.decide(facts, answer, here: here)
  }

  /// Puts the new address in the place of the one that was given, with what proved its file there.
  private func adopt(_ url: URL, proof: LinkProof, allowsLocal: Bool) {
    guard var original = saved.request.mirrors.first else { return }
    let old = original.url.absoluteString, new = url.absoluteString
    original.url = url
    // A mirror at the same address, also one a server named, is this one now.
    saved.request.mirrors = [original] + saved.request.mirrors.dropFirst().filter { $0.url != url }
    saved.foundMirrors.removeAll { $0.url == url }
    saved.request.allowsLocalAddresses = allowsLocal
    // What proved the old address's file says nothing about the new one, and what the old one sent is the new one's file.
    saved.validators[old] = nil
    saved.validators[new] = proof.validator
    if let sent = saved.contributions.removeValue(forKey: old) { saved.contributions[new, default: ByteRanges()].insert(sent) }
    for digest in proof.digests where !saved.found.contains(where: { $0.algorithm == digest.algorithm }) { saved.found.append(digest) }
    if saved.type == nil { saved.type = proof.type }
    // Whether the new server can go on is found out by its first answer.
    saved.warnings.removeAll { $0 == .cannotContinue }
    saved.error = nil
    isRenewing = false
    buildSources()
    dirty = true
  }
}

/// What showed that a new address has a download's file, which the download keeps.
struct LinkProof: Sendable, Hashable {
  var validator: DownloadValidator?
  /// Checksums of the whole file that the new address's server sent.
  var digests: [DownloadDigest]
  var type: String?
}

/// How a new address for a download's file shows that it has the same file (`DownloadEngine.replaceLink`), apart from the
/// download, so that what it decides can be tested by itself. Everything it asks is small: two stretches of 64 KB at most.
enum LinkComparison {
  /// What's asked: these stretches of the file, or its first byte where nothing is here to compare.
  struct Asking: Sendable {
    var url: URL
    var ranges: [Range<Int64>]
    var allowsLocal: Bool
    var signIn: DownloadSignIn?
    var referrer: URL?
  }

  /// What the new address said about its file.
  struct Answer: Sendable, Hashable {
    var size: Int64?
    var validator: DownloadValidator?
    /// Checksums of the whole file that its server sent.
    var digests: [DownloadDigest] = []
    var type: String?
    /// Whether it sent exactly the stretches that were asked for, of one file, so that they can be compared.
    var sentParts = false
    /// Their bytes, in the order they were asked for.
    var parts: [Data] = []
  }

  /// What's known of the download's own file.
  struct Facts: Sendable, Hashable {
    var known: Int64?
    /// What proved the old address's file.
    var previous: DownloadValidator?
    var digests: [DownloadDigest]
    var hasStrongCheck: Bool
    /// Whether anything of the file stays, which then has to be the new address's file.
    var hasBytes: Bool
    /// Whether those bytes are on this device, where they can be compared.
    var readsBytes: Bool
  }

  /// The stretches that are compared: the start of what's here, and its end.
  static func samples(of done: ByteRanges, length: Int64) -> [Range<Int64>] {
    guard length > 0, let first = done.ranges.first, let last = done.ranges.last else { return [] }
    let start = first.lowerBound..<min(first.upperBound, first.lowerBound + length)
    let end = max(last.lowerBound, last.upperBound - length)..<last.upperBound
    return start == end ? [start] : [start, end]
  }

  /// Whether the new address has the download's file, and can go on with it. Throws why not.
  static func decide(_ facts: Facts, _ answer: Answer, here: [Data]) throws -> LinkProof {
    if let known = facts.known, let size = answer.size, known != size { throw DownloadLinkRefusal.otherSize(new: size, old: known) }
    if ExpectedDigests.conflict(facts.digests, with: answer.digests) { throw DownloadLinkRefusal.otherFile }
    let proof = LinkProof(validator: answer.validator, digests: answer.digests, type: answer.type)
    // Nothing stays, so there's nothing that has to fit: the download begins with the new address.
    guard facts.hasBytes else { return proof }
    guard answer.size != nil else { throw DownloadLinkRefusal.cannotTell }
    let sameValidator = facts.previous.map { $0.isSame(as: answer.validator) } ?? false
    let sameChecksum = facts.digests.contains { mine in
      !mine.algorithm.isWeak && answer.digests.contains { $0.algorithm == mine.algorithm && $0.value == mine.value }
    }
    if facts.readsBytes, answer.sentParts {
      // Where the bytes can be compared, they decide, also against a validator that claims the same.
      guard !here.isEmpty, here == answer.parts else { throw DownloadLinkRefusal.otherFile }
    } else if !sameValidator, !sameChecksum {
      throw DownloadLinkRefusal.cannotTell
    }
    // A server that only sends whole files can only go on where it proves the file the way the old one did (`acceptFirst`).
    guard answer.sentParts || sameValidator else { throw DownloadLinkRefusal.cannotContinue }
    // From one request to the next, its validator has to show that the file stays the same, or a checksum at the end.
    guard answer.validator != nil || facts.hasStrongCheck || sameChecksum else { throw DownloadLinkRefusal.cannotContinue }
    return proof
  }

  /// Asks a web server for the stretches, one request each, with the sign-in only for the new address's own site.
  static func ask(_ asking: Asking, with client: WebClient) async throws -> Answer {
    var answer = Answer()
    let origin = WebOrigin(asking.url)
    for (index, range) in asking.ranges.enumerated() {
      var request = WebClient.Request(url: asking.url)
      request.headers["Range"] = "bytes=\(range.lowerBound)-\(range.upperBound - 1)"
      // The first answer may as well say what the file adds up to (RFC 9530).
      if index == 0 { request.headers["Want-Repr-Digest"] = DigestFields.wanted }
      request.allowsLocal = asking.allowsLocal
      request.signIn = asking.signIn
      request.signInOrigin = origin
      request.referrer = asking.referrer
      let length = Int(range.upperBound - range.lowerBound)
      let loaded: (data: Data, answer: WebClient.Answer)
      do {
        loaded = try await client.load(request, limit: length, cutsOff: true, timeout: .seconds(30))
      } catch let redirect as RedirectedElsewhere {
        throw DownloadError.unsupported(scheme: redirect.url.scheme ?? "")
      }
      let facts = loaded.answer.facts
      // Less than what's here: its size says enough.
      if facts.status == 416, let size = facts.range?.size {
        answer.size = size
        answer.sentParts = false
        return answer
      }
      guard facts.isSuccess else {
        let signedIn = asking.signIn != nil && WebOrigin(loaded.answer.url) == origin
        throw DownloadError.answer(facts.status, host: loaded.answer.host, signedIn: signedIn)
      }
      // Packed on the way, its bytes aren't the file's own.
      let isPart = facts.status == 206 && facts.encoding == nil && facts.range?.range == range && loaded.data.count == length
      if index == 0 {
        answer.size = facts.size
        answer.validator = facts.validator
        answer.digests = facts.encoding == nil ? facts.digests : []
        answer.type = facts.type
        answer.sentParts = isPart
      } else if !isPart || facts.size != answer.size || facts.validator != answer.validator {
        // The second answer has to be a part of the same file as the first.
        answer.sentParts = false
      }
      guard answer.sentParts else { break }
      answer.parts.append(loaded.data)
    }
    if !answer.sentParts { answer.parts = [] }
    return answer
  }

  /// Asks a server that isn't a web server the same, such as an SFTP or FTP server through a saved connection. Its address is
  /// checked like a web server's first: only one the person typed may be on this device or in the same network.
  static func ask(_ asking: Asking, source: any DownloadSource, checkedBy addresses: AddressGuard) async throws -> Answer {
    _ = try await addresses.checkServer(of: asking.url, allowsLocal: asking.allowsLocal)
    let file = try await source.describe(asking.url)
    var answer = Answer(size: file.size, validator: file.fingerprint.map { DownloadValidator(etag: $0) }, type: file.type)
    answer.sentParts = file.readsFromAnywhere
    guard file.readsFromAnywhere else { return answer }
    for range in asking.ranges {
      let length = range.upperBound - range.lowerBound
      let collected = CollectedBytes(limit: Int(length))
      try await source.read(asking.url, from: range.lowerBound, count: length, fingerprint: file.fingerprint) { data in collected.add(data) }
      let data = collected.data
      guard Int64(data.count) == length else {
        answer.sentParts = false
        answer.parts = []
        break
      }
      answer.parts.append(data)
    }
    return answer
  }
}

/// Bytes that a server hands over in pieces, up to a limit, from where a closure can't keep a variable of its own.
final class CollectedBytes: Sendable {
  private let bytes = Mutex(Data())
  let limit: Int

  init(limit: Int) { self.limit = max(limit, 0) }

  /// Keeps what fits. False once there's enough.
  func add(_ data: Data) -> Bool {
    bytes.withLock { all -> Bool in
      all.append(data.prefix(max(limit - all.count, 0)))
      return all.count < limit
    }
  }

  var data: Data { bytes.withLock { $0 } }
}
