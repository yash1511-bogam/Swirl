import AppKit
import SwiftUI
import TorrentEngine

/// What the Live Activity shows.
@MainActor
@Observable
final class LiveActivityModel {
  enum Phase { case moving, paused, done }

  /// The transfer's name, or a summary such as "3 downloads".
  fileprivate(set) var title = ""
  fileprivate(set) var phase = Phase.moving
  fileprivate(set) var isUploading = false
  /// Combined progress, or nil while no size is known.
  fileprivate(set) var progress: Double?
  fileprivate(set) var eta: Double?
  fileprivate(set) var downloadRate = 0.0
  fileprivate(set) var uploadRate = 0.0
  /// The first few transfers, and how many there are in all.
  fileprivate(set) var items: [ActiveTransfers.Item] = []
  fileprivate(set) var count = 0

  fileprivate(set) var isPointedAt = false
  fileprivate(set) var isOpen = false
  /// The Mac's theme. Swirl can have another one, and the menu bar follows the wallpaper.
  fileprivate(set) var isDark = true
}

/// Shows what's moving as a Live Activity in the menu bar: a small pill with the progress, which opens a card.
///
/// Swirl draws it itself. The system's own activities can't tell when the pointer is over them and keep still, only the frontmost app can start
/// one, and they need macOS 27.3.
@MainActor
final class LiveActivityController {
  enum Action { case pauseAll, resumeAll, open }

  private let model = LiveActivityModel()
  private let act: (Action) -> Void
  private var item: NSStatusItem?
  private var panel: LiveActivityPanel?
  private var ending: Task<Void, Never>?
  private var lastCompletion = Date.distantPast
  private static let doneTime: Duration = .seconds(4)
  #if DEBUG
  private var sample: Task<Void, Never>?
  #endif

  /// When the card went away, to know a click that did it from the next one.
  private var lastClosing = TimeInterval.zero

  init(act: @escaping (Action) -> Void) {
    self.act = act
    readTheme()
    DistributedNotificationCenter.default().addObserver(self, selector: #selector(readTheme), name: Notification.Name("AppleInterfaceThemeChangedNotification"), object: nil, suspensionBehavior: .deliverImmediately)
  }

  @objc private func readTheme() { set(\.isDark, UserDefaults.standard.string(forKey: "AppleInterfaceStyle") == "Dark") }

  func update(_ active: ActiveTransfers, uploadRate: Double, isEnabled: Bool) {
    #if DEBUG
    if sample != nil { return }
    #endif
    guard isEnabled else { return remove() }
    if active.isEmpty { stopped() } else { show(active, uploadRate: uploadRate) }
  }

  private func show(_ active: ActiveTransfers, uploadRate: Double) {
    ending?.cancel()
    ending = nil
    let count = active.items.count
    set(\.title, count == 1 ? active.items[0].name : active.items.allSatisfy { $0.direction == .download } ? String(localized: "\(count) downloads") : String(localized: "\(count) transfers"))
    set(\.isUploading, !active.isDownloading)
    set(\.progress, active.progress)
    set(\.eta, active.eta)
    set(\.downloadRate, active.downloadRate)
    set(\.uploadRate, uploadRate)
    set(\.items, Array(active.items.prefix(3)))
    set(\.count, count)
    set(\.phase, .moving)
    showPill()
  }

  /// Something arrived, so when nothing else moves, that's good news.
  func completed() { lastCompletion = .now }

  func remove() {
    ending?.cancel()
    ending = nil
    panel?.close()
    panel = nil
    model.isOpen = false
    model.isPointedAt = false
    if let item { NSStatusBar.system.removeStatusItem(item) }
    item = nil
  }

  /// Only what's different, so that nothing is drawn again without a reason.
  private func set<Value: Equatable>(_ path: ReferenceWritableKeyPath<LiveActivityModel, Value>, _ value: Value) {
    if model[keyPath: path] != value { model[keyPath: path] = value }
  }

  private func stopped() {
    guard item != nil, ending == nil else { return }
    if model.phase == .moving, !model.isUploading, Date.now.timeIntervalSince(lastCompletion) < 5 {
      model.phase = .done
      model.progress = 1
      describe()
      ending = Task { [weak self] in
        try? await Task.sleep(for: Self.doneTime)
        if !Task.isCancelled { self?.remove() }
      }
    } else if model.isOpen {
      // Paused from its own card, which offers to carry on for as long as it's open.
      model.phase = .paused
      describe()
    } else if model.phase != .done {
      remove()
    }
  }

  // MARK: Menu bar

  private func showPill() {
    if item == nil {
      let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
      self.item = item
      guard let button = item.button else { return }
      button.target = self
      button.action = #selector(toggle)
      button.sendAction(on: [.leftMouseDown, .rightMouseDown])
      button.setAccessibilityTitle(String(localized: "Live Activity"))
      let pill = LiveActivityHost(rootView: LiveActivityPill(model: model)) { [weak self] isOver in self?.model.isPointedAt = isOver }
      pill.translatesAutoresizingMaskIntoConstraints = false
      pill.sizingOptions = .intrinsicContentSize
      button.addSubview(pill)
      NSLayoutConstraint.activate([
        pill.leadingAnchor.constraint(equalTo: button.leadingAnchor), pill.trailingAnchor.constraint(equalTo: button.trailingAnchor),
        pill.centerYAnchor.constraint(equalTo: button.centerYAnchor),
      ])
      pill.onResize = { [weak item] width in if let item, abs(item.length - width) > 0.5 { item.length = width } }
    }
    describe()
  }

  private func describe() {
    let state: String = switch model.phase {
    case .paused: String(localized: "Paused")
    case .done: String(localized: "Done")
    case .moving: model.isUploading ? "↑ " + Format.rate(model.uploadRate, idle: Format.zeroRate) : model.progress.map { Format.percent($0) } ?? String(localized: "Preparing…")
    }
    item?.button?.setAccessibilityValue(model.title + ", " + state)
  }

  // MARK: Card

  @objc private func toggle() {
    if model.isOpen { close() } else if ProcessInfo.processInfo.systemUptime - lastClosing > 0.3 { open() }
  }

  private func open() {
    // The window is a little larger than the pill, and all of it can be clicked.
    guard let window = item?.button?.window, let screen = window.screen ?? NSScreen.main else { return }
    let card = LiveActivityCard(model: model) { [weak self] action in
      self?.act(action)
      if action == .open { self?.close() }
    }
    let panel = LiveActivityPanel(content: card, below: window.frame, on: screen) { [weak self] in self?.close() }
    self.panel?.close()
    self.panel = panel
    panel.orderFrontRegardless()
    withAnimation(.spring(duration: 0.42, bounce: 0.22)) { model.isOpen = true }
  }

  func close() {
    guard model.isOpen, let panel else { return }
    self.panel = nil
    lastClosing = ProcessInfo.processInfo.systemUptime
    panel.stopWatching()
    withAnimation(.smooth(duration: 0.24)) { model.isOpen = false } completion: { panel.close() }
    if model.phase == .paused { remove() }
  }
}

#if DEBUG
extension LiveActivityController {
  /// Moves on its own, so that the numbers can be watched. Meanwhile the real transfers aren't shown, so there's only ever one pill.
  func showSample(_ kind: Int) {
    sample?.cancel()
    sample = Task { [weak self] in
      var progress = 0.42
      while !Task.isCancelled {
        progress = min(progress + 0.006, 0.99)
        let rate = 12_400_000 * Double.random(in: 0.9...1.1)
        self?.show(ActiveTransfers([], others: Self.samples(kind, progress, rate)), uploadRate: rate / 5)
        if kind == 3 {
          self?.completed()
          self?.stopped()
          return
        }
        try? await Task.sleep(for: .seconds(1))
      }
    }
  }

  private static func samples(_ kind: Int, _ progress: Double, _ rate: Double) -> [ActiveTransfers.Item] {
    let film = ActiveTransfers.Item(id: "1", name: "Sintel (2010) 4K.mkv", direction: .download, progress: progress, rate: rate, goal: 3_600_000_000)
    if kind == 2 { return [.init(id: "1", name: "Fedora Workstation 44 Live", direction: .upload, progress: 0.6, rate: rate / 5, goal: 2_000_000_000)] }
    guard kind == 1 else { return [film] }
    let system = ActiveTransfers.Item(id: "2", name: "Ubuntu 26.04 LTS Desktop", direction: .download, progress: progress / 2, rate: rate / 3, goal: 6_400_000_000)
    return [film, system] + (3...5).map { .init(id: "\($0)", name: "Blender Studio – Open Movie Collection \($0)", direction: .download, progress: progress / 3, rate: 900_000, goal: 2_000_000_000) }
  }
}
#endif

/// The pill in the menu bar. The button around it gets the clicks, and this only notices the pointer.
private final class LiveActivityHost: NSHostingView<LiveActivityPill> {
  private let pointed: (Bool) -> Void
  var onResize: ((CGFloat) -> Void)?

  init(rootView: LiveActivityPill, pointed: @escaping (Bool) -> Void) {
    self.pointed = pointed
    super.init(rootView: rootView)
    addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
  }

  required init(rootView: LiveActivityPill) { fatalError("Made in code only") }
  required init?(coder: NSCoder) { fatalError("Made in code only") }

  override func hitTest(_ point: NSPoint) -> NSView? { nil }
  override func mouseEntered(with event: NSEvent) { pointed(true) }
  override func mouseExited(with event: NSEvent) { pointed(false) }
  override func invalidateIntrinsicContentSize() {
    super.invalidateIntrinsicContentSize()
    let width = intrinsicContentSize.width
    if width > 0 { onResize?(width) }
  }
}

/// The card below the pill. It takes neither the focus nor the place of the app in front.
private final class LiveActivityPanel: NSPanel {
  private var monitors: [Any] = []
  private var observer: (any NSObjectProtocol)?
  /// Room for the shadow and for the card's spring.
  private static let margin: CGFloat = 32

  init(content: LiveActivityCard, below pill: NSRect, on screen: NSScreen, dismiss: @escaping @MainActor () -> Void) {
    super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
    isReleasedWhenClosed = false
    level = .popUpMenu
    backgroundColor = .clear
    isOpaque = false
    hasShadow = false
    collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
    let host = NSHostingView(rootView: content.padding(Self.margin).frame(maxHeight: .infinity, alignment: .top))
    host.sizingOptions = .minSize
    contentView = host
    // Tall enough for what may be added while it's open. The free part lets clicks through.
    let width = LiveActivityCard.width + Self.margin * 2, height: CGFloat = 340
    let x = min(max(pill.midX - width / 2, screen.frame.minX - Self.margin + 8), screen.frame.maxX - width + Self.margin - 8)
    setFrame(NSRect(x: x, y: pill.minY - 4 + Self.margin - height, width: width, height: height), display: false)

    let clicks: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown]
    // A click on the pill is the pill's own.
    if let monitor = NSEvent.addGlobalMonitorForEvents(matching: clicks, handler: { _ in if !pill.contains(NSEvent.mouseLocation) { MainActor.assumeIsolated { dismiss() } } }) { monitors.append(monitor) }
    if let monitor = NSEvent.addLocalMonitorForEvents(matching: clicks.union(.keyDown), handler: { [weak self] event in
      if event.type == .keyDown ? event.keyCode == 53 : event.window !== self && !pill.contains(NSEvent.mouseLocation) { MainActor.assumeIsolated { dismiss() } }
      return event
    }) { monitors.append(monitor) }
    observer = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main) { _ in MainActor.assumeIsolated { dismiss() } }
  }

  override var canBecomeKey: Bool { false }

  func stopWatching() {
    monitors.forEach(NSEvent.removeMonitor)
    monitors = []
    if let observer { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
    observer = nil
  }

  override func close() {
    stopWatching()
    super.close()
  }
}
