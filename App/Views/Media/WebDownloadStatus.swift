import DownloadKit
import Foundation

/// A web download in words, the same on the Mac, iPhone and iPad. Android has its own in `ui/media/WebWords.kt`.
enum WebDownloadStatus {
  /// Everything that fits on one line: "45% · 1.2 GB of 3.9 GB · 38.5 MB/s · Connections: 6 · Mirrors: 2 · 2 min remaining".
  static func describe(_ download: WebDownload) -> String { choices(download)[0] }

  /// The same, and shorter ones for where that doesn't fit into a line, which leave out what matters least first.
  static func choices(_ download: WebDownload) -> [String] {
    let status = download.status
    let percent = status.progress.map { Format.percent($0) }
    let sizes = status.size.map { String(localized: "\(Format.bytes(status.received)) of \(Format.bytes($0))") } ?? Format.bytes(status.received)
    let started = status.received > 0 ? sizes : nil
    var all: [[String?]]
    switch status.state {
    case .queued:
      let word = download.note.isHeld ? String(localized: "Waiting") : String(localized: "Queued")
      all = [[word, percent, started], [word, percent]]
    case .connecting: all = [[String(localized: "Connecting…"), percent, started], [String(localized: "Connecting…")]]
    case .downloading where status.received == 0 && status.speed < 1:
      all = [[String(localized: "Preparing…")]]
    case .downloading:
      let rate = status.speed >= 1 ? Format.rate(status.speed) : nil
      let lanes = status.connections.count > 1 ? String(localized: "Connections: \(status.connections.count)") : nil
      let mirrors = download.mirrorsInUse > 1 ? String(localized: "Mirrors: \(download.mirrorsInUse)") : nil
      let eta = status.timeLeft.flatMap { $0 >= 1 ? $0 : nil }
      let time = eta.map { String(localized: "\(Format.eta($0)) remaining") }
      all = [
        [percent, sizes, rate, lanes, mirrors, time], [percent, sizes, rate, time], [percent, rate, time], [percent, rate, eta.map { Format.eta($0) }],
        [percent, rate], [percent ?? sizes],
      ]
    case .paused: all = [[String(localized: "Paused"), percent, started], [String(localized: "Paused"), percent], [String(localized: "Paused")]]
    case .checking:
      let checked = status.checked.map { Format.percent($0) }
      all = [[String(localized: "Checking…"), checked, status.size.map { Format.bytes($0) }], [String(localized: "Checking…"), checked]]
    case .done:
      let size = status.size.map { Format.bytes($0) } ?? (status.received > 0 ? Format.bytes(status.received) : nil)
      all = [[size, status.url.host(percentEncoded: false)], [size]]
    case .failed: return [status.message ?? String(localized: "Error")]
    }
    let lines = all.map { $0.compactMap(\.self).joined(separator: " · ") }.reduce(into: [String]()) { if !$1.isEmpty, !$0.contains($1) { $0.append($1) } }
    return lines.isEmpty ? [String(localized: "Done")] : lines
  }

  /// "HTTP/2" for what DownloadKit calls "h2".
  static func transport(_ name: String?) -> String? {
    switch name?.lowercased() {
    case nil: nil
    case "h3"?: "HTTP/3"
    case "h2"?: "HTTP/2"
    case let other?: other.uppercased()
    }
  }

  /// What a place the file comes from does now.
  static func state(_ source: DownloadSourceStatus) -> String {
    switch source.state {
    case .unused: String(localized: "Not needed so far")
    case .inUse: String(localized: "In use")
    case .waiting: String(localized: "Tried again later")
    case .dropped: String(localized: "No longer used")
    }
  }

  /// Whether a pause or a lost connection costs what arrived, and why.
  static func continuing(_ status: DownloadStatus) -> String {
    status.canContinue
      ? String(localized: "The server proves that the file is still the same, so it goes on where it stopped after a pause or a lost connection.")
      : String(localized: "The server can’t prove that the file is still the same, so it starts over after a pause.")
  }

  /// The bytes one connection loads: "1.2 GB – 1.8 GB".
  static func part(_ connection: DownloadConnection) -> String {
    Format.bytes(connection.position) + " – " + (connection.end.map { Format.bytes($0) } ?? "…")
  }
}

extension LinkFacts.Kind {
  var symbol: String {
    switch self {
    case .magnet: "link"
    case .torrent: "arrow.up.arrow.down.circle"
    case .metalink: "list.bullet.rectangle"
    case .videoPage: "play.rectangle.on.rectangle"
    case .page: "square.grid.2x2"
    case .file: "doc"
    }
  }
}

extension ContentKind {
  var symbol: String {
    switch self {
    case .webPage: "globe"
    case .program: "app"
    case .archive: "archivebox"
    case .diskImage: "opticaldiscdrive"
    case .document: "doc.text"
    case .image: "photo"
    case .video: "film"
    case .audio: "music.note"
    case .torrent: "arrow.up.arrow.down.circle"
    case .text: "text.alignleft"
    }
  }
}

extension DownloadError {
  /// The server wants a name and password, didn't take them, or wants the person signed in on its site.
  var wantsSignIn: Bool {
    switch self {
    case .needsSignIn, .signInRefused, .forbidden: true
    default: false
    }
  }
}
