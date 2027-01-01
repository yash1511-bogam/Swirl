import Foundation

/// What the person asks for when adding web downloads: one link or many, where they go, and what comes with them.
public struct DownloadOrder: Sendable, Hashable {
  /// Web, FTP and SFTP addresses, with series written out (`LinkBatch`). Magnet links are left out.
  public var links: [URL]
  public var destination: DownloadDestination
  /// The name for a single file. Several get the names their servers suggest.
  public var name: String?
  /// Checksums of a single file, given by hand.
  public var digests: [DownloadDigest]
  /// Other places with the same single file.
  public var mirrors: [URL]
  /// Its size, where something other than the server said so, such as a page.
  public var size: Int64?
  /// A name and password, cookies or headers for the site `signInSite`, or the first link's site without one. Links to any
  /// other site never get it: not another host, port or scheme.
  public var signIn: DownloadSignIn?
  public var signInSite: URL?
  /// The page the links were on.
  public var referrer: URL?
  /// The person typed the address, so it may be on this device or in the same network.
  public var typedByPerson: Bool
  /// The most connections to one server, nil for the standard.
  public var connections: Int?
  /// Bytes per second for each of them, besides the limits for everything.
  public var speedLimit: Int?
  /// Lets a destination that can load files itself do so: the bytes never pass through this device then.
  public var letsDestinationFetch: Bool
  public var looksForChecksumFile: Bool

  public init(
    links: [URL], destination: DownloadDestination, name: String? = nil, digests: [DownloadDigest] = [], mirrors: [URL] = [], size: Int64? = nil,
    signIn: DownloadSignIn? = nil, signInSite: URL? = nil, referrer: URL? = nil, typedByPerson: Bool = false, connections: Int? = nil,
    speedLimit: Int? = nil, letsDestinationFetch: Bool = false, looksForChecksumFile: Bool = true
  ) {
    self.links = links
    self.destination = destination
    self.name = name
    self.digests = digests
    self.mirrors = mirrors
    self.size = size
    self.signIn = signIn
    self.signInSite = signInSite
    self.referrer = referrer
    self.typedByPerson = typedByPerson
    self.connections = connections
    self.speedLimit = speedLimit
    self.letsDestinationFetch = letsDestinationFetch
    self.looksForChecksumFile = looksForChecksumFile
  }
}

/// One download that's ready to be added, and what signs it in. The caller keeps the sign-in in its encrypted store, apart
/// from the request, which is saved as it is.
public struct PlannedDownload: Sendable, Hashable {
  public var request: DownloadRequest
  public var signIn: DownloadSignIn?

  public init(request: DownloadRequest, signIn: DownloadSignIn?) {
    self.request = request
    self.signIn = signIn
  }
}

/// Turns what the person asks for into downloads, the same on every device.
public enum DownloadPlanner {
  /// The most downloads one order becomes.
  public static let limit = DownloadLinks.limit

  public static func plan(_ order: DownloadOrder, makeID: () -> DownloadID = { DownloadID() }) -> [PlannedDownload] {
    var seen: Set<String> = []
    var links: [(url: URL, embedded: DownloadSignIn?)] = []
    for link in order.links {
      let (url, embedded) = DownloadSignIn.split(link)
      guard let scheme = url.scheme?.lowercased(), ["http", "https", "ftp", "ftps", "sftp"].contains(scheme), !(url.host() ?? "").isEmpty,
        seen.insert(url.absoluteString).inserted
      else { continue }
      links.append((url, embedded))
      if links.count == limit { break }
    }
    let isSingle = links.count == 1
    let site = (order.signInSite ?? order.links.first).flatMap { WebOrigin(DownloadSignIn.split($0).url) }
    let given = order.signIn.flatMap { $0.isEmpty ? nil : $0 }
    let name = order.name?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
    return links.map { link in
      var signIn = link.embedded
      if let given, let site, WebOrigin(link.url) == site { signIn = merge(given, link.embedded) }
      // A mirror is another server, so it never gets a sign-in, and one written into its address is dropped.
      let mirrors = isSingle ? order.mirrors.map { DownloadSignIn.split($0).url }.filter { $0 != link.url }.map { DownloadMirror($0) } : []
      let request = DownloadRequest(
        id: makeID(), url: link.url, mirrors: mirrors, destination: order.destination, name: isSingle ? name : nil, digests: isSingle ? order.digests : [],
        size: isSingle ? order.size.flatMap { $0 >= 0 ? $0 : nil } : nil, allowsLocalAddresses: order.typedByPerson && isSingle,
        connections: order.connections.map { min(max($0, 1), 16) }, referrer: order.referrer, looksForChecksumFile: order.looksForChecksumFile,
        speedLimit: order.speedLimit.flatMap { $0 > 0 ? $0 : nil }, letsDestinationFetch: order.letsDestinationFetch && signIn == nil)
      return PlannedDownload(request: request, signIn: signIn)
    }
  }

  /// The files a Metalink file lists, each with its mirrors, checksums and parts. `names` picks some of them.
  public static func plan(
    _ metalink: Metalink, into destination: DownloadDestination, names: Set<String>? = nil, connections: Int? = nil, makeID: () -> DownloadID = { DownloadID() }
  ) -> [PlannedDownload] {
    metalink.files.prefix(limit).filter { names?.contains($0.name) ?? true }.compactMap { file in
      guard var request = file.request(into: destination, connections: connections) else { return nil }
      request.id = makeID()
      return PlannedDownload(request: request, signIn: nil)
    }
  }

  /// The addresses of the files on a page that are of the chosen kinds, in the page's order. Magnet links among them are
  /// for the torrent engine, and stay among the addresses for the caller to hand over.
  public static func links(on page: PageLinks, kinds: Set<ContentKind>) -> [URL] {
    Array(page.links(of: kinds).map(\.url).prefix(limit))
  }

  /// The person's sign-in, with a name and password from the address where the person gave none.
  private static func merge(_ given: DownloadSignIn, _ embedded: DownloadSignIn?) -> DownloadSignIn {
    guard let embedded, !given.hasPassword else { return given }
    var merged = given
    merged.user = embedded.user
    merged.password = embedded.password
    return merged
  }
}

/// Which downloads wait while the queue's conditions or a time plan hold back every transfer, and which go on afterwards.
public enum DownloadHolding {
  public struct Decision: Sendable, Hashable {
    /// To pause now, and to remember as held.
    public var pause: [DownloadID]
    /// To let go on, because nothing holds them back anymore.
    public var resume: [DownloadID]
    /// What's held from now on.
    public var held: Set<DownloadID>
  }

  /// - Parameters:
  ///   - downloads: Every download, in the queue's order, with its state.
  ///   - held: Those that were held before. One the person paused or removed meanwhile is no longer among them.
  ///   - isHeldBack: Whether everything has to wait now.
  public static func decide(_ downloads: [(id: DownloadID, state: DownloadState)], held: Set<DownloadID>, isHeldBack: Bool) -> Decision {
    let known = Set(downloads.map(\.id))
    if isHeldBack {
      // A check only reads what's on this device already, so it's left to finish.
      let moving = downloads.filter { [.queued, .connecting, .downloading].contains($0.state) && !held.contains($0.id) }.map(\.id)
      return Decision(pause: moving, resume: [], held: held.intersection(known).union(moving))
    }
    let waiting = downloads.filter { held.contains($0.id) && $0.state == .paused }.map(\.id)
    return Decision(pause: [], resume: waiting, held: [])
  }
}

extension String {
  fileprivate var nilIfEmpty: String? { isEmpty ? nil : self }
}
