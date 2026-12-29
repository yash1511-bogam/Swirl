#if DEBUG
import CloudStorage
import MediaKit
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

  /// Notes when touches would have had to wait for more than a quarter of a second, in the file after `-stalls`.
  static func watchMainThread() {
    guard let path = value("-stalls") else { return }
    Task {
      let clock = ContinuousClock()
      var notes = ""
      while true {
        let start = clock.now
        try? await Task.sleep(for: .milliseconds(50))
        let late = clock.now - start - .milliseconds(50)
        guard late > .milliseconds(250) else { continue }
        notes += "\(Date.now.formatted(date: .omitted, time: .standard)) \(Int(late / .milliseconds(1))) ms\n"
        try? notes.write(toFile: path, atomically: true, encoding: .utf8)
      }
    }
  }

  /// Samples never look for a real one: `-update 0.99`.
  static func pretendUpdate(_ app: AppModel) {
    guard let version = value("-update"), let page = URL(string: "https://github.com/yash1511-bogam/Swirl/releases") else { return }
    let notes = """
      Safer with strangers, and nothing gets lost

      Uploads and downloads carry on where they were, also after a crash or
      an update in the middle.

      - **Cloud storage:** unfinished uploads continue the next time you open Swirl.
      - **Links:** a link from another app always asks first.
      """
    app.updates.show(AppRelease(tag: "v" + version, notes: notes, download: page, page: page))
  }

  // SURVEY BEGIN
  private static func walk(_ view: UIView, _ depth: Int, _ text: inout String) {
    let name = String(describing: type(of: view)).prefix(70), frame = view.convert(view.bounds, to: nil), safe = view.safeAreaInsets, room = view.directionalLayoutMargins
    if depth < 60, frame.width > 0 {
      let numbers = [frame.minX, frame.minY, frame.width, frame.height].map { String(format: "%.1f", $0) }.joined(separator: " ")
      text += String(repeating: " ", count: depth) + name + " " + numbers
      text += " safe \(safe.top),\(safe.left),\(safe.bottom),\(safe.right) m \(room.leading),\(room.trailing)" + (view.isHidden ? " hidden" : "") + "\n"
    }
    for next in view.subviews { walk(next, depth + 1, &text) }
  }

  static func survey() {
    guard let path = value("-survey") else { return }
    Task {
      while true {
        try? await Task.sleep(for: .seconds(2))
        var text = ""
        for case let scene as UIWindowScene in UIApplication.shared.connectedScenes {
          text += "status \(scene.statusBarManager?.statusBarFrame ?? .zero)\n"
          for window in scene.windows {
            text += "window \(window.frame) safe \(window.safeAreaInsets)\n"
            walk(window, 0, &text)
          }
        }
        try? text.write(toFile: path, atomically: true, encoding: .utf8)
      }
    }
  }
  // SURVEY END

  /// Fills the app with samples instead of starting the engine.
  static func prepare(_ app: AppModel) {
    survey()
    UserDefaults.standard.set(value("-screen") != "welcome", forKey: "hasCompletedOnboarding")
    app.settings.compactRows = has("-compact")
    app.settings.alternativeSpeedsEnabled = has("-slow")
    app.phone.sort = value("-sort").flatMap(TransferSort.init) ?? .queue
    if value("-screen") != "cloud-empty" { app.cloud.showSample() }
    if value("-screen") == "empty" {
      app.store.showNothing()
      announce(after: .seconds(2))
      return
    }
    if value("-screen") != "media-empty" { app.media.showSamples(withProblem: !SampleDrive.isForStores) }
    for step in 0..<90 {
      let wave = 0.72 + 0.22 * sin(Double(step) / 7) + 0.06 * sin(Double(step) / 2.3)
      app.history.add(download: 34_100_000 * wave, upload: 4_070_000 * (0.8 + 0.2 * cos(Double(step) / 9)))
    }
    app.store.showSamples(SampleDrive.isForStores ? TorrentSnapshot.forStores : TorrentSnapshot.samples)
    if has("-landscape") { rotate() }
    if value("-screen") != "feeds-empty" { app.feeds.showSamples() }
    if !has("-quiet") { app.pretendFinished(["Fedora Workstation 44 Live", "Debian 13 netinst"]) }
    show(app)
  }

  private static func show(_ app: AppModel) {
    // The engine reports every second, and so does this.
    Task {
      while true {
        try? await Task.sleep(for: .seconds(1))
        app.tick()
      }
    }
    if UIDevice.current.userInterfaceIdiom == .pad { calmSidebar() }
    let navigator = app.navigator, store = app.store
    if let tab = value("-tab").flatMap(AppTab.init) { navigator.open(tab) }
    if let filter = value("-filter").flatMap(TransferFilter.init) { store.sidebarSelection = .filter(filter) }
    let first = store.torrents[Int(value("-index") ?? "0") ?? 0]
    Task {
      // The empty vault takes the sample away when it's opened, so it's opened first.
      await app.cloud.load()
      if value("-screen") != "cloud-empty" { app.cloud.showSample() }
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
      case "torrent": if let data = sampleTorrent() { _ = try? store.enqueue(data: data, sourceName: "Sample") }
      case "widgets": navigator.showsWidgetGallery = true
      case "remove": store.requestRemoval([first.id], deleteData: false)
      case "delete": store.requestRemoval([first.id], deleteData: true)
      case "search": store.searchText = "Nothing like it"
      case "wifi": app.conditions.pretend(.mobileData)
      case "battery": app.conditions.pretend(.lowBattery)
      case "toast":
        Task {
          while true {
            navigator.say(String(localized: "Magnet link copied"), symbol: "link")
            try? await Task.sleep(for: .seconds(1.5))
          }
        }
      case "rename": store.renameTarget = first
      case "label": store.labelEditorTarget = [first.id]
      case "error": store.presentedError = PresentedError(title: String(localized: "Couldn’t Add the Torrent"), message: "The file isn’t a torrent.")
      case "magnet-invalid":
        store.magnetDraft = "magnet:?this-is-not-one"
        store.isAddingMagnet = true
      case "media-empty", "media-choices", "media-links": navigator.open(.media)
      case "cloud-empty", "connect", "connection-edit": navigator.open(.cloud)
      case "feeds-empty", "feed", "feed-edit": navigator.open(.feeds)
      case "feed-add":
        navigator.open(.feeds)
        store.isAddingFeed = true
      case "browser-empty":
        navigator.open(.cloud)
        navigator.cloud = [CloudLocation(account: SampleDrive.account.id, path: ""), CloudLocation(account: SampleDrive.account.id, path: "Music")]
      case "browser-error":
        navigator.open(.cloud)
        navigator.cloud = [CloudLocation(account: UUID(), path: "")]
      case "player-error": navigator.player = StreamRequest(file: URL(filePath: "/nowhere.mkv"), name: "Sintel (2010) 1080p.mkv")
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

  /// With a keyboard, as simulators have one, the sidebar's chosen row is blue as long as the arrow keys would move it, and grey on pages
  /// that have something for them. In pictures it's always the same.
  private static func calmSidebar() {
    func calm(_ view: UIView) {
      guard let list = view as? UICollectionView else { return view.subviews.forEach(calm) }
      list.allowsFocus = false
      // That doesn't take it from a row that has it already. What can't be touched can't have it, and the rows themselves look the same.
      guard SampleDrive.isForStores, list.isUserInteractionEnabled, let window = list.window else { return }
      list.isUserInteractionEnabled = false
      UIFocusSystem.focusSystem(for: list)?.requestFocusUpdate(to: window)
      UIFocusSystem.focusSystem(for: list)?.updateFocusIfNeeded()
    }
    Task {
      while true {
        for case let scene as UIWindowScene in UIApplication.shared.connectedScenes { scene.windows.forEach(calm) }
        try? await Task.sleep(for: .milliseconds(500))
      }
    }
  }

  private static func rotate() {
    Task {
      // Asked too early, before the window is in front, it's forgotten.
      for _ in 0..<40 {
        try? await Task.sleep(for: .milliseconds(300))
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        if !scenes.isEmpty, scenes.allSatisfy(\.effectiveGeometry.interfaceOrientation.isLandscape) { return }
        for scene in scenes { scene.requestGeometryUpdate(.iOS(interfaceOrientations: .landscapeRight)) }
      }
    }
  }

  /// What a link leads to, for looking at the choices.
  static let link: MediaInfo = {
    var info = MediaInfo(title: "Big Buck Bunny – 60 fps 4K")
    info.author = "Blender Studio"
    info.duration = 635
    if SampleDrive.isForStores { info.thumbnail = "https://i.ytimg.com/vi/aqz-KE-bpKQ/hqdefault.jpg" }
    info.qualities = [
      .init(height: 2160, fps: 60, bytes: 642_000_000), .init(height: 1440, fps: 60, bytes: 398_000_000), .init(height: 1080, fps: 60, bytes: 312_976_000),
      .init(height: 720, bytes: 118_000_000), .init(height: 480, bytes: 61_000_000),
    ]
    info.compatibleHeight = 1080
    return info
  }()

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
