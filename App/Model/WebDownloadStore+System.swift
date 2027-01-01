import DownloadKit
import Foundation
import NetworkRoute

/// The system's own downloads, which go on while the app is suspended or not running at all: iOS's background
/// `URLSession` (`BackgroundDownloads` in the iOS app). They load the parts a web download lent to them, and offer them back
/// once they're there (`WebDownloadStore.takeBack`).
@MainActor
protocol SystemDownloads: AnyObject {
  /// Starts loading what a download lent.
  func load(_ handOff: DownloadHandOff)
  /// Stops loading a download's parts, and gives back what it hasn't loaded, so that the download's own connections take it.
  func stop(_ id: String)
  /// The store opened what was saved, so what arrived meanwhile can be taken in now.
  func loaded()
}

/// Handing web downloads to the system's own downloads while the app is away, and taking back what they loaded. The
/// download's state stays DownloadKit's: what the system loads is lent to it there, so nothing is loaded twice, and the
/// whole file is checked as always once every part is in it.
extension WebDownloadStore {
  /// Whether the system may load web downloads by itself now. It goes straight to the server, which only fits a route for
  /// web downloads that goes direct: it can't go through Swirl's relay to a proxy or a VPN, or keep to one interface.
  static func systemCanLoad(router: NetworkRouter = .shared) -> Bool { router.decide(for: .webDownloads) == .direct }

  /// Lends what's missing of the downloads that run or wait for their turn to the system, in the queue's order. Nothing is
  /// lent while the queue's conditions hold everything back, or while the route doesn't let the system go by itself.
  func lendToSystem() async {
    guard let system, hasLoaded, waiting == nil else { return }
    guard Self.systemCanLoad() else {
      noteSystemRoute(isDirect: false)
      return
    }
    noteSystemRoute(isDirect: true)
    for download in downloads where [.queued, .connecting, .downloading].contains(download.state) && download.note.cloud == nil && !download.note.isHeld {
      guard let handOff = await engine.handOff(DownloadID(download.id)) else { continue }
      change(download.id) { $0.isWithSystem = true }
      system.load(handOff)
    }
    publish()
  }

  /// Says why web downloads wait for the app, while the route doesn't let the system go by itself.
  func noteSystemRoute(isDirect: Bool) {
    let notice: String? =
      isDirect || system == nil
      ? nil
      : String(localized: "iOS can’t download from the web by itself while web downloads go through Swirl’s proxy or VPN, so they wait until Swirl is open again.")
    if systemNotice != notice { systemNotice = notice }
  }

  /// A part that the system loaded into `file`, with the status and headers of its answer and the address it came from.
  func takeBack(_ id: String, range: Range<Int64>, from file: URL, address: URL?, status: Int, headers: [String: String]) async -> DownloadTakeBack {
    // Until the list is open, a download that's there may not be known yet.
    guard hasLoaded else { return .later(.notFound) }
    guard notes[id] != nil else { return .refused(.notFound) }
    return await engine.takeBack(DownloadID(id), range: range, from: file, address: address, status: status, headers: headers)
  }

  /// The system won't load a part after all, so the download's own connections do, once it runs.
  func giveBack(_ id: String, range: Range<Int64>) async {
    await engine.giveBack(DownloadID(id), range: range)
  }

  /// What a download has lent to the system, to find parts that nobody loads any more, such as after a forced quit.
  func lent(_ id: String) async -> [Range<Int64>] { await engine.lent(DownloadID(id)) }

  /// The system has nothing of this download any more.
  func systemFinished(_ id: String) {
    guard notes[id]?.isWithSystem == true else { return }
    change(id) { $0.isWithSystem = false }
    publish()
  }

  /// What the system loads of a download comes back here: it was paused, removed or started over, or has to wait.
  func stopSystem(_ id: String) {
    guard notes[id]?.isWithSystem == true else { return }
    system?.stop(id)
    change(id) { $0.isWithSystem = false }
  }

  /// The downloads that have something with the system, by ID.
  var withSystem: [String] { notes.values.filter(\.isWithSystem).map(\.id) }
}
