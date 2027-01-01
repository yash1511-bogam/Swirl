import Foundation

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// What the system's own background downloads need to go on with a download while the app is suspended (iOS).
public struct DownloadHandOff: Sendable, Hashable {
  /// One request for bytes that are missing.
  public struct Part: Sendable, Hashable, Codable {
    public var range: Range<Int64>
    /// Where the download's own connections were last answered, after redirects they checked. The system follows redirects
    /// of its background downloads by itself, so it's sent where no more should come.
    public var url: URL
    /// `Range`, `If-Range`, `Accept-Encoding` and `User-Agent`, and nothing that signs in.
    public var headers: [String: String]

    public init(range: Range<Int64>, url: URL, headers: [String: String]) {
      self.range = range
      self.url = url
      self.headers = headers
    }
  }

  public var id: DownloadID
  public var size: Int64
  public var parts: [Part]

  /// The usual length of a part: few and large, as the system prefers, but small enough that a part that's cut off by a
  /// forced quit costs little.
  public static let partSize: Int64 = 16 << 20
  /// The most parts one download is lent in. A larger file gets longer parts.
  public static let mostParts = 256
  /// Less than this isn't worth it: the app finishes it in the moment it has.
  public static let smallest: Int64 = 8 << 20
}

/// What became of a part that the system loaded, once it was offered back.
public enum DownloadTakeBack: Sendable, Hashable {
  /// Its bytes are in the file now.
  case joined
  /// It can't be used: another part of the file, another file, or a download that's gone. The bytes are given back to the
  /// download's own connections, if it still has any.
  case refused(DownloadError)
  /// It couldn't be written now, such as while the device is locked. It can be offered again later.
  case later(DownloadError)
}

// MARK: Handing over to the system (iOS)

extension DownloadEngine {
  /// Lends what's missing of a download to the system's background downloads, which load it while the app is suspended.
  /// Its own connections finish what they hold and leave the rest alone, until parts are taken back (`takeBack`) or given
  /// back (`giveBack`). Nil if it can't be lent: then it waits for the app. Only a download in a folder, without a sign-in,
  /// from a web server that can send parts and prove the file is the same, can be, and only once its first answer of this
  /// run came. A part is never lent twice.
  public func handOff(_ id: DownloadID, partSize: Int64 = DownloadHandOff.partSize, mostParts: Int = DownloadHandOff.mostParts) async -> DownloadHandOff? {
    guard let download = downloads[id], await download.canHandOff() else { return nil }
    return await download.lend(userAgent: configuration.userAgent, partSize: max(partSize, 1 << 20), mostParts: max(mostParts, 1))
  }

  /// Takes back a part that the system loaded in the background into `file`, with the status and headers of its answer.
  /// It's only used if the answer is the part that was lent, of the same file, from an address that may be visited.
  public func takeBack(_ id: DownloadID, range: Range<Int64>, from file: URL, address: URL?, status: Int, headers: [String: String]) async -> DownloadTakeBack {
    guard let download = downloads[id] else { return .refused(.notFound) }
    return await download.takeBack(range: range, from: file, address: address, status: status, headers: headers)
  }

  /// The system won't load this part after all: the download's own connections may.
  public func giveBack(_ id: DownloadID, range: Range<Int64>) async {
    await downloads[id]?.giveBack(range)
  }

  /// What's lent to the system now, for finding parts that nobody loads any more.
  public func lent(_ id: DownloadID) async -> [Range<Int64>] {
    await downloads[id]?.saved.lent.ranges ?? []
  }
}

extension FileDownload {
  /// What's there or on its way: the bytes the connections don't have to load.
  var taken: ByteRanges {
    guard !saved.lent.isEmpty else { return saved.done }
    var all = saved.done
    all.insert(saved.lent)
    return all
  }

  func canHandOff() async -> Bool {
    guard case .folder = request.destination, saved.state != .done, saved.state != .paused, saved.state != .failed, saved.canContinue,
      let size = saved.size, saved.partPath != nil, let url = request.url, ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
      let key = request.mirrors.first?.url.absoluteString, saved.validators[key]?.ifRange != nil
    else { return false }
    // A run that hasn't had its first answer yet may still move its first connection anywhere.
    if runner != nil, !isSetUp { return false }
    // Without a checksum that shows whether parts belong together, bytes are only joined to those of the same place.
    if !hasStrongCheck, saved.contributions.contains(where: { $0.key != key && !$0.value.isEmpty }) { return false }
    let missing = taken.gaps(in: 0..<size).reduce(Int64(0)) { $0 + ($1.upperBound - $1.lowerBound) }
    guard missing >= DownloadHandOff.smallest else { return false }
    // Sign-ins stay with Swirl: the system's downloads don't get them.
    let signIn = await context.signIns?.signIn(for: id)
    return signIn == nil || signIn?.isEmpty == true
  }

  func lend(userAgent: String, partSize: Int64, mostParts: Int) async -> DownloadHandOff? {
    guard let size = saved.size, let original = request.url, let key = request.mirrors.first?.url.absoluteString, let ifRange = saved.validators[key]?.ifRange
    else { return nil }
    // Where the first place last answered, which its own connections checked on the way, or else the address itself.
    let url = sources.first(where: \.isOriginal)?.answeredAt ?? sources.first(where: \.isOriginal)?.url ?? original
    guard (try? await context.client.addresses.check(url, allowsLocal: request.allowsLocalAddresses)) != nil else { return nil }
    // The connections keep what they hold now, and take nothing more.
    for state in lanes.values { _ = state.lane.cut() }
    var held = taken
    for state in lanes.values where state.lane.end > state.lane.start { held.insert(state.lane.start..<state.lane.end) }
    let gaps = held.gaps(in: 0..<size)
    let missing = gaps.reduce(Int64(0)) { $0 + ($1.upperBound - $1.lowerBound) }
    guard missing > 0 else { return nil }
    let length = max(partSize, (missing + Int64(mostParts) - 1) / Int64(mostParts))
    var ranges: [Range<Int64>] = []
    for gap in gaps {
      var start = gap.lowerBound
      while start < gap.upperBound, ranges.count < mostParts {
        let end = min(start + length, gap.upperBound)
        ranges.append(start..<end)
        start = end
      }
    }
    guard !ranges.isEmpty else { return nil }
    for range in ranges { saved.lent.insert(range) }
    let headers = ["If-Range": ifRange, "Accept-Encoding": "identity", "User-Agent": userAgent]
    let parts = ranges.map { range in
      var own = headers
      own["Range"] = "bytes=\(range.lowerBound)-\(range.upperBound - 1)"
      return DownloadHandOff.Part(range: range, url: url, headers: own)
    }
    // Written down before the system has any of it, so that a restart never loads it here too.
    await saveNow()
    publish(force: true)
    return DownloadHandOff(id: id, size: size, parts: parts)
  }

  func takeBack(range: Range<Int64>, from file: URL, address: URL?, status: Int, headers: [String: String]) async -> DownloadTakeBack {
    guard case .folder(let folder) = request.destination, saved.state != .done, let size = saved.size, let path = saved.partPath, let url = request.url,
      let key = request.mirrors.first?.url.absoluteString, range.lowerBound >= 0, range.upperBound <= size, !range.isEmpty, saved.lent.contains(range)
    else {
      await giveBack(range)
      return .refused(.wrongAnswer)
    }
    // The system may have been led on to an address that nothing here checked.
    if let address, (try? await context.client.addresses.check(address, allowsLocal: request.allowsLocalAddresses)) == nil {
      await giveBack(range)
      return .refused(.localAddress(host: address.host() ?? ""))
    }
    guard let response = HTTPURLResponse(url: address ?? url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers) else {
      await giveBack(range)
      return .refused(.wrongAnswer)
    }
    let facts = ResponseFacts(response)
    guard status == 206, facts.encoding == nil, facts.range?.range == range, facts.range?.size == size else {
      await giveBack(range)
      // With `If-Range`, a whole answer means that the file changed.
      return .refused(status == 200 ? .changed : .wrongAnswer)
    }
    guard let known = saved.validators[key], known.isSame(as: facts.validator) else {
      await giveBack(range)
      return .refused(.changed)
    }
    let target: PartFile
    if let part {
      target = part
    } else if let reopened = await offActorQuietly({ PartFile.reopen(in: folder, path: path) }) ?? nil {
      target = reopened
    } else {
      // A file that's there can't be opened while the device is locked. One that's gone won't come back.
      let unfinished = folder.appending(path: path, directoryHint: .notDirectory)
      if await offActorQuietly({ FileManager.default.fileExists(atPath: unfinished.path) }) == true {
        return .later(.file(reason: String(localized: "Part of the file is missing.")))
      }
      await giveBack(range)
      return .refused(.file(reason: String(localized: "Part of the file is missing.")))
    }
    do {
      try await offActor {
        guard let handle = try? FileHandle(forReadingFrom: file) else { throw DownloadError.cutOff }
        defer { try? handle.close() }
        var offset = range.lowerBound
        while offset < range.upperBound, let chunk = try handle.read(upToCount: Int(min(4 << 20, range.upperBound - offset))), !chunk.isEmpty {
          try target.write(chunk, at: offset)
          offset += Int64(chunk.count)
        }
        guard offset == range.upperBound else { throw DownloadError.cutOff }
        try target.sync()
      }
    } catch let error as DownloadError where error == .cutOff {
      await giveBack(range)
      return .refused(.cutOff)
    } catch {
      // The system's file stays where it is, and is offered again once the disk can be written.
      return .later(DownloadError.known(error))
    }
    // The file may have changed on the server while this was written, and with that what was lent was given up.
    guard saved.lent.contains(range) else { return .refused(.changed) }
    saved.lent.remove(range)
    saved.done.insert(range)
    saved.contributions[key, default: ByteRanges()].insert(range)
    await saveNow()
    publish(force: true)
    return .joined
  }

  func giveBack(_ range: Range<Int64>) async {
    guard !saved.lent.isEmpty, !range.isEmpty else { return }
    saved.lent.remove(range)
    await saveNow()
    publish(force: true)
  }
}
