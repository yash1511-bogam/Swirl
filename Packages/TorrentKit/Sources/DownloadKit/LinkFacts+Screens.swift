import Foundation

/// What the screens that add links need to know before anything is asked of a server.
extension LinkFacts {
  /// A link to a page of a well-known video site, decided the way `LinkInspector.inspect` would decide it, without asking the
  /// site first: the media downloader's, with a page and a file to choose instead. Nil for other links, and for addresses there
  /// that end like files, which only their server can tell.
  public static func videoSite(_ url: URL) -> LinkFacts? {
    guard ["http", "https"].contains(url.scheme?.lowercased() ?? ""), VideoSites.contains(url) else { return nil }
    let ending = DownloadNames.ending(of: url.lastPathComponent)
    guard ending.isEmpty || DownloadNames.scriptEndings.contains(ending) else { return nil }
    return LinkFacts(kind: .videoPage, alternatives: [.page, .file], url: url, isConfirmed: false)
  }

  /// The name a file at `url` is likely to get, for a preview of many links: the cleaned last part of its address, or its
  /// server where it has none.
  public static func likelyName(of url: URL) -> String {
    if let part = DownloadNames.lastPart(url), let name = DownloadNames.clean(part.removingPercentEncoding ?? part) { return name }
    return AddressRules.host(of: url) ?? url.absoluteString
  }
}

extension ContentKind {
  /// What a file probably is by the ending of its name, for its icon. Nil where the ending says nothing.
  public init?(fileName: String) {
    guard let kind = ContentSniffer.kind(ofEnding: DownloadNames.ending(of: fileName)) else { return nil }
    self = kind
  }
}
