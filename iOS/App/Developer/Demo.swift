#if DEBUG
import SwiftUI
import TorrentEngine

/// Debug-only launch arguments that show any screen with sample data, for looking at them:
/// `simctl launch <device> app.bitrig.swirl.ios -demo -screen detail -section files`.
@MainActor
enum Demo {
  private static let arguments = ProcessInfo.processInfo.arguments
  static let isOn = arguments.contains("-demo")
  static func has(_ name: String) -> Bool { arguments.contains(name) }
  static func value(_ name: String) -> String? {
    guard let index = arguments.firstIndex(of: name), arguments.indices.contains(index + 1) else { return nil }
    return arguments[index + 1]
  }

  /// Says that the screen can be photographed, by making the file after `-ready`.
  private static func announce(after delay: Duration) {
    guard let path = value("-ready") else { return }
    Task {
      try? await Task.sleep(for: delay)
      FileManager.default.createFile(atPath: path, contents: nil)
    }
  }

  /// Fills the app with samples instead of starting the engine.
  static func prepare(_ app: AppModel) {
    UserDefaults.standard.set(value("-screen") != "welcome", forKey: "hasCompletedOnboarding")
    app.settings.compactRows = has("-compact")
    app.settings.alternativeSpeedsEnabled = has("-slow")
    app.phone.sort = value("-sort").flatMap(TransferSort.init) ?? .queue
    app.cloud.showSample()
    if value("-screen") == "empty" {
      app.store.showNothing()
      announce(after: .seconds(2))
      return
    }
    app.media.showSamples()
    for step in 0..<90 {
      let wave = 0.72 + 0.22 * sin(Double(step) / 7) + 0.06 * sin(Double(step) / 2.3)
      app.history.add(download: 34_100_000 * wave, upload: 4_070_000 * (0.8 + 0.2 * cos(Double(step) / 9)))
    }
    app.store.showSamples()
    app.feeds.showSamples()
    app.pretendFinished(["Fedora Workstation 44 Live", "Debian 13 netinst"])
    show(app)
  }

  private static func show(_ app: AppModel) {
    let navigator = app.navigator, store = app.store
    if let tab = value("-tab").flatMap(AppTab.init) { navigator.open(tab) }
    if let filter = value("-filter").flatMap(TransferFilter.init) { store.sidebarSelection = .filter(filter) }
    let first = store.torrents[Int(value("-index") ?? "0") ?? 0]
    Task {
      try? await Task.sleep(for: .milliseconds(500))
      switch value("-screen") {
      case "detail":
        navigator.section = value("-section").flatMap(DetailSection.init) ?? .general
        if UIDevice.current.userInterfaceIdiom == .pad { store.selection = [first.id] } else { navigator.transfers = [first.id] }
      case "select":
        navigator.startSelecting(with: first.id)
        navigator.selected.formUnion(store.torrents.dropFirst(2).prefix(2).map(\.id))
      case "add": navigator.isAdding = true
      case "overview": navigator.showsOverview = true
      case "filters": navigator.showsFilters = true
      case "help": navigator.showsHelp = true
      case "magnet":
        store.magnetDraft = "magnet:?xt=urn:btih:08ada5a7a6183aae1e09d831df6748d566095a10&dn=Sintel&tr=udp%3A%2F%2Ftracker.opentrackr.org%3A1337"
        store.isAddingMagnet = true
      case "create": store.isCreatingTorrent = true
      case "torrent": if let data = sampleTorrent() { try? store.enqueue(data: data, sourceName: "Sample") }
      case "remove": store.requestRemoval([first.id], deleteData: false)
      case "settings":
        navigator.open(.settings)
        if let page = value("-page").flatMap(SettingsPage.init) { navigator.settings = [page] }
      case "browser":
        navigator.open(.cloud)
        navigator.cloud = [CloudLocation(account: SampleDrive.account.id, path: "")]
      case "player": if let file = value("-file") { navigator.player = StreamRequest(file: URL(filePath: file), name: "Big Buck Bunny (4K, 60 fps)") }
      default: break
      }
      announce(after: .seconds(2))
    }
  }

  private static func sampleTorrent() -> Data? {
    let folder = URL.temporaryDirectory.appending(path: "Blender Studio – Open Movies")
    for name in ["Films/Spring.mp4", "Films/Sprite Fright.mp4", "Soundtracks/Spring.flac", "Extras/Poster.png", "Read Me.txt"] {
      let file = folder.appending(path: name)
      try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
      try? Data(count: name.count * 40_000).write(to: file)
    }
    var options = TorrentCreator.Options()
    options.trackerTiers = [["udp://tracker.opentrackr.org:1337/announce"]]
    options.comment = "Films by the Blender Studio, free to share."
    return try? TorrentCreator().create(from: folder, options: options) { _ in }
  }
}

/// `-dark`, `-light` and `-text accessibility3` for a single launch.
struct DemoOptions: ViewModifier {
  func body(content: Content) -> some View {
    if Demo.has("-dark") { content.preferredColorScheme(.dark) } else if Demo.has("-light") { content.preferredColorScheme(.light) } else { content }
  }
}

extension TorrentStore {
  func showNothing() { showSamples([]) }
}
#endif
