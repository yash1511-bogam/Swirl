import Foundation

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// What a link leads to, as far as could be found out.
public struct LinkFacts: Sendable, Hashable {
  public enum Kind: String, Sendable, Codable, CaseIterable {
    case magnet
    case torrent
    case metalink
    /// A page with a video or a song that the media downloader can get.
    case videoPage
    /// Another web page, whose linked files can be chosen by kind (`LinkInspector.pageLinks`).
    case page
    /// An ordinary file, for a web download.
    case file
  }

  public var kind: Kind
  /// What else it could be, for the person to choose instead.
  public var alternatives: [Kind]
  /// Where it leads, after redirects.
  public var url: URL
  /// The name the file would get.
  public var name: String?
  /// The media type the server gave.
  public var type: String?
  public var size: Int64?
  /// Whether the server can send it in parts and prove it's the same file, so that a download of it can continue.
  public var canContinue: Bool?
  /// Whether the server was asked. False when it couldn't be, and the kind is a guess from the address.
  public var isConfirmed: Bool
  /// Why the server couldn't be asked, or what it answered instead of the file.
  public var problem: DownloadError?

  public init(
    kind: Kind, alternatives: [Kind] = [], url: URL, name: String? = nil, type: String? = nil, size: Int64? = nil, canContinue: Bool? = nil,
    isConfirmed: Bool, problem: DownloadError? = nil
  ) {
    self.kind = kind
    self.alternatives = alternatives
    self.url = url
    self.name = name
    self.type = type
    self.size = size
    self.canContinue = canContinue
    self.isConfirmed = isConfirmed
    self.problem = problem
  }
}

/// The one place that decides what a link is: a magnet link, a torrent file, a Metalink file, a page with a video, another
/// page, or a file. It asks the server first, and reads no more than the start of the answer. The person can choose otherwise
/// from `LinkFacts.alternatives`. It also reads what's behind a page or a Metalink link.
public struct LinkInspector: Sendable {
  public var network: any DownloadNetwork
  /// Servers that aren't web servers, by the start of their addresses, such as "sftp".
  public var sources: [String: any DownloadSource]
  /// Whether a page has a video or a song the media downloader can get, such as a lookup with yt-dlp. Without it, a list of
  /// well-known sites decides.
  public var recognizesVideo: (@Sendable (URL) async -> Bool)?
  public var userAgent: String

  public init(
    network: any DownloadNetwork = RoutedDownloadNetwork(), sources: [String: any DownloadSource] = [:], recognizesVideo: (@Sendable (URL) async -> Bool)? = nil,
    userAgent: String = "Swirl/1.0"
  ) {
    self.network = network
    self.sources = sources
    self.recognizesVideo = recognizesVideo
    self.userAgent = userAgent
  }

  private var client: WebClient { WebClient(network: network, userAgent: userAgent, timeout: 20) }

  /// - Parameter typedByPerson: The person typed the address, so it may be on this device or in the same network.
  public func inspect(_ link: URL, signIn: DownloadSignIn? = nil, typedByPerson: Bool = false) async -> LinkFacts {
    let (url, embedded) = DownloadSignIn.split(link)
    let scheme = url.scheme?.lowercased() ?? ""
    if scheme == "magnet" { return LinkFacts(kind: .magnet, url: url, isConfirmed: true) }
    if scheme != "http" && scheme != "https" { return await inspect(other: url, scheme: scheme, typedByPerson: typedByPerson) }
    var request = WebClient.Request(url: url)
    request.headers["Range"] = "bytes=0-\(ContentSniffer.window - 1)"
    request.allowsLocal = typedByPerson
    request.signIn = signIn ?? embedded
    request.signInOrigin = WebOrigin(url)
    let client = client, sent = request
    do {
      let (facts, answered, start) = try await withDeadline(.seconds(30)) { () async throws -> (ResponseFacts, URL, Data) in
        let connection = client.makeConnection()
        defer { connection.close() }
        let answer = try await client.send(sent, on: connection)
        var start = Data()
        while start.count < ContentSniffer.window, let chunk = try await answer.exchange.next() { start.append(chunk) }
        answer.exchange.cancel()
        return (answer.facts, answer.url, start.prefix(ContentSniffer.window))
      }
      guard facts.isSuccess else {
        let problem = DownloadError.answer(facts.status, host: AddressRules.host(of: answered) ?? "", signedIn: sent.signIn?.isEmpty == false)
        return Self.guess(answered, problem: problem)
      }
      return await decide(facts, url: answered, start: start)
    } catch let redirect as RedirectedElsewhere {
      if redirect.url.scheme?.lowercased() == "magnet" { return LinkFacts(kind: .magnet, url: redirect.url, isConfirmed: true) }
      return LinkFacts(kind: .file, url: redirect.url, isConfirmed: false, problem: .unsupported(scheme: redirect.url.scheme ?? ""))
    } catch {
      return Self.guess(url, problem: DownloadError.known(error, host: AddressRules.host(of: url) ?? ""))
    }
  }

  private func inspect(other url: URL, scheme: String, typedByPerson: Bool) async -> LinkFacts {
    guard let source = sources[scheme] else {
      return LinkFacts(kind: .file, url: url, name: DownloadNames.clean(url.lastPathComponent), isConfirmed: false, problem: .unsupported(scheme: scheme))
    }
    do {
      // An SFTP or FTP server may be on this device or in the same network only when the person typed it, as a web server.
      _ = try await client.addresses.checkServer(of: url, allowsLocal: typedByPerson)
      let file = try await source.describe(url)
      let name = DownloadNames.clean(file.name ?? url.lastPathComponent)
      let kind: LinkFacts.Kind = DownloadNames.ending(of: name ?? "") == "torrent" ? .torrent : .file
      return LinkFacts(kind: kind, url: url, name: name, type: file.type, size: file.size, canContinue: file.readsFromAnywhere, isConfirmed: true)
    } catch {
      return LinkFacts(kind: .file, url: url, name: DownloadNames.clean(url.lastPathComponent), isConfirmed: false, problem: DownloadError.known(error))
    }
  }

  private func decide(_ facts: ResponseFacts, url: URL, start: Data) async -> LinkFacts {
    let type = facts.type ?? ""
    let ending = DownloadNames.ending(of: facts.fileName ?? url.lastPathComponent)
    let sniffed = ContentSniffer.kind(of: start)
    let name = DownloadNames.choose(person: nil, server: facts.fileName, url: url, original: nil, type: facts.type)
    let canContinue = facts.status == 206 && facts.validator != nil
    var result = LinkFacts(kind: .file, url: url, name: name, type: facts.type, size: facts.size, canContinue: canContinue, isConfirmed: true)
    let vague = type.isEmpty || type == "application/octet-stream" || type == "binary/octet-stream" || type == "text/plain"
    if type == "application/x-bittorrent" || sniffed == .torrent || ending == "torrent" && vague {
      result.kind = .torrent
      result.alternatives = [.file]
    } else if Metalink.mediaTypes.contains(type) || ["meta4", "metalink"].contains(ending) && (vague || type.hasSuffix("xml")) {
      result.kind = .metalink
      result.alternatives = [.file]
    } else if type == "text/html" || type == "application/xhtml+xml" || vague && sniffed == .webPage {
      let isVideo = await isVideoPage(url)
      result.kind = isVideo ? .videoPage : .page
      result.alternatives = isVideo ? [.page, .file] : [.videoPage, .file]
      result.name = nil
      result.canContinue = nil
    } else if type.hasPrefix("video/") || type.hasPrefix("audio/") {
      // A video file can also go through the media downloader, which can convert it.
      result.alternatives = [.videoPage]
    }
    return result
  }

  private func isVideoPage(_ url: URL) async -> Bool {
    if let recognizesVideo { return await recognizesVideo(url) }
    return VideoSites.contains(url)
  }

  /// A guess from the address alone, for when the server couldn't be asked.
  static func guess(_ url: URL, problem: DownloadError?) -> LinkFacts {
    let name = url.lastPathComponent
    let ending = DownloadNames.ending(of: name)
    let kind: LinkFacts.Kind
    if ending == "torrent" {
      kind = .torrent
    } else if ["meta4", "metalink"].contains(ending) {
      kind = .metalink
    } else if VideoSites.contains(url) {
      kind = .videoPage
    } else if !ending.isEmpty, !DownloadNames.scriptEndings.contains(ending) {
      kind = .file
    } else {
      kind = .page
    }
    let alternatives = LinkFacts.Kind.allCases.filter { $0 != kind && $0 != .magnet }
    return LinkFacts(kind: kind, alternatives: alternatives, url: url, name: kind == .file ? DownloadNames.clean(name) : nil, isConfirmed: false, problem: problem)
  }

  /// The files linked on the page at `url`, to choose from by kind.
  public func pageLinks(_ url: URL, signIn: DownloadSignIn? = nil, typedByPerson: Bool = false) async throws -> PageLinks {
    let (data, answer) = try await load(url, limit: PageLinks.pageLimit, cutsOff: true, signIn: signIn, typedByPerson: typedByPerson)
    let type = answer.facts.type ?? ""
    guard type == "text/html" || type == "application/xhtml+xml" || ContentSniffer.isWebPage([UInt8](data.prefix(ContentSniffer.window))) else {
      throw DownloadError.unreadable(what: String(localized: "This address doesn’t lead to a web page."))
    }
    return PageLinks(html: data, base: answer.url)
  }

  /// The Metalink file at `url`.
  public func metalink(_ url: URL, signIn: DownloadSignIn? = nil, typedByPerson: Bool = false) async throws -> Metalink {
    let (data, answer) = try await load(url, limit: Metalink.limit, cutsOff: false, signIn: signIn, typedByPerson: typedByPerson)
    return try Metalink(data, base: answer.url)
  }

  /// Loads a small answer from `link` as a whole, with what signs it in. Also for Metalink+Torrents.swift.
  func load(_ link: URL, limit: Int, cutsOff: Bool, signIn: DownloadSignIn?, typedByPerson: Bool) async throws -> (Data, WebClient.Answer) {
    let (url, embedded) = DownloadSignIn.split(link)
    var request = WebClient.Request(url: url)
    request.allowsLocal = typedByPerson
    request.signIn = signIn ?? embedded
    request.signInOrigin = WebOrigin(url)
    do {
      let (data, answer) = try await client.load(request, limit: limit, cutsOff: cutsOff)
      guard answer.facts.isSuccess else {
        throw DownloadError.answer(answer.facts.status, host: answer.host, signedIn: request.signIn?.isEmpty == false)
      }
      return (data, answer)
    } catch let redirect as RedirectedElsewhere {
      throw DownloadError.unsupported(scheme: redirect.url.scheme ?? "")
    } catch is CancellationError {
      throw CancellationError()
    } catch {
      throw DownloadError.known(error, host: AddressRules.host(of: url) ?? "")
    }
  }
}

/// Sites whose pages are videos or songs for the media downloader, for when nothing better can tell.
enum VideoSites {
  static let hosts: Set<String> = [
    "youtube.com", "youtu.be", "youtube-nocookie.com", "vimeo.com", "dailymotion.com", "dai.ly", "twitch.tv", "tiktok.com", "instagram.com",
    "facebook.com", "fb.watch", "x.com", "twitter.com", "reddit.com", "redd.it", "soundcloud.com", "bandcamp.com", "bilibili.com", "b23.tv",
    "nicovideo.jp", "rumble.com", "streamable.com", "ted.com", "vk.com", "ok.ru", "mixcloud.com", "odysee.com", "bitchute.com", "kick.com",
    "threads.net", "pinterest.com", "loom.com", "wistia.com", "brightcove.com", "arte.tv", "zdf.de", "ardmediathek.de", "bbc.co.uk",
  ]

  static func contains(_ url: URL) -> Bool {
    guard var host = AddressRules.host(of: url) else { return false }
    if host.hasPrefix("www.") { host.removeFirst(4) }
    return hosts.contains(host) || hosts.contains { host.hasSuffix("." + $0) }
  }
}
