import DownloadKit
import Foundation

// What the screens of every app need about web downloads: words they show the same way, Android's through the bridge, and
// the way into Downloads for links that it looks at first.

extension TorrentStore {
  /// Shows Downloads with links that it asks about first, to find out what they are and offer the choices for that.
  /// Links for the media downloader go through `downloadMedia(from:)`, which was decided already.
  func downloadLinks(_ text: String) {
    linksDraft = text
    sidebarSelection = .media
    mediaRequest += 1
  }
}

extension DownloadCheck {
  /// A short line for a download's card: what the file was checked with, or that it couldn't be. The details have `message`.
  var line: String? {
    let kind = algorithm?.label ?? ""
    switch result {
    case .pending: return nil
    case .nothingToCheck: return String(localized: "Nothing to check against")
    case .fetchedByDestination: return String(localized: "Not checked here: the service downloaded it")
    case .matched:
      switch origin {
      case .byHand: return String(localized: "Checked with the \(kind) checksum you entered")
      case .metalink: return String(localized: "Checked with \(kind) from its Metalink file")
      case .checksumFile: return String(localized: "Checked with \(kind) published next to it")
      case .server, nil: return String(localized: "Checked with \(kind) from the server")
      }
    }
  }
}

extension LinkFacts.Kind {
  /// What a link is, as the person chooses what to take it as.
  var title: String {
    switch self {
    case .magnet: String(localized: "Magnet Link")
    case .torrent: String(localized: "Torrent")
    case .metalink: String(localized: "Metalink File")
    case .videoPage: String(localized: "Video or Audio")
    case .page: String(localized: "Files on the Page")
    case .file: String(localized: "File")
    }
  }
}

extension WebDownload {
  /// How many of the places it comes from it loads from now.
  var mirrorsInUse: Int { status.sources.count { $0.state == .inUse } }

  /// It stopped because its server wants a name and password, or didn't take the ones it got.
  var asksForSignIn: Bool {
    switch status.error {
    case .needsSignIn?, .signInRefused?: true
    default: false
    }
  }
}

extension DownloadSignIn {
  /// What the person typed: a name and password, cookies the way a browser sends them, and headers one per line as
  /// "Name: value". Nil when all of it is empty.
  static func typed(user: String, password: String, cookies: String, headers: String) -> DownloadSignIn? {
    var fields: [String: String] = [:]
    for line in headers.split(whereSeparator: \.isNewline).prefix(32) {
      guard let colon = line.firstIndex(of: ":") else { continue }
      let name = line[..<colon].trimmingCharacters(in: .whitespaces)
      let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
      if !name.isEmpty, !value.isEmpty { fields[name] = value }
    }
    let name = user.trimmingCharacters(in: .whitespacesAndNewlines)
    let cookies = cookies.trimmingCharacters(in: .whitespacesAndNewlines)
    let signIn = DownloadSignIn(
      user: name.isEmpty ? nil : name, password: password.isEmpty ? nil : password, cookies: cookies.isEmpty ? nil : cookies, headers: fields)
    return signIn.isEmpty ? nil : signIn
  }

  /// How many of the typed lines aren't headers, so that the person can be told before anything is sent.
  static func unreadableHeaders(_ text: String) -> Int {
    text.split(whereSeparator: \.isNewline).count { line in
      guard let colon = line.firstIndex(of: ":") else { return !line.allSatisfy(\.isWhitespace) }
      return line[..<colon].allSatisfy(\.isWhitespace) || line[line.index(after: colon)...].allSatisfy(\.isWhitespace)
    }
  }
}
