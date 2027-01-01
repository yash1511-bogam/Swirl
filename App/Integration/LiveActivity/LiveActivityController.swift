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
  /// The paired server whose transfers these are, while the app follows it, or nil for this Mac's own.
  fileprivate(set) var server: String?
  /// Whether the card may pause and resume them: a server may only let this Mac look.
  fileprivate(set) var mayControl = true

  fileprivate(set) var isPointedAt = false
  fileprivate(set) var isOpen = false
}

/// Shows what's moving as a Live Activity in the menu bar: a small pill with the progress, which opens a card.
///
/// Swirl draws it itself. The system's own activities can't tell when the pointer is over them and keep still, only the frontmost app can start
/// one, and they need macOS 27.3.
@MainActor
final class LiveActivityController {
  enum Action { case pauseAll, resumeAll, open }

  private let model = LiveActivityModel()
  /// Gets what the card's buttons ask, with the paired server whose transfers the card showed then, or nil for this Mac's own.
  private let act: (Action, _ server: String?) -> Void
  /// Covers the card like the windows while Swirl is locked, because it shows the transfers' names.
  private let lock: AppLock
  private var item: NSStatusItem?
  private var pill: LiveActivityHost?
  /// Takes the clicks on the pill (LiveActivityShield).
  private var shield: LiveActivityShield?
  private var panel: LiveActivityPanel?
  private var ending: Task<Void, Never>?
  private var lastCompletion = Date.distantPast
  private static let doneTime: Duration = .seconds(4)
  #if DEBUG
  private var sample: Task<Void, Never>?
  #endif

  /// When the card went away, to know a click that did it from the next one.
  private var lastClosing = TimeInterval.zero
  /// The paired server that's shown, whose transfers it shows instead of this Mac's while the app's connection to it is current.
  private var following: ServerWidgets.Followed?
  /// The ID of the server whose transfers the card shows now, set together with the model's `server`.
  private var serverShown: String?
  /// This Mac's own, for when nothing of a server is followed.
  private var local: (active: ActiveTransfers, uploadRate: Double, isEnabled: Bool)?

  init(lock: AppLock, act: @escaping (Action, _ server: String?) -> Void) {
    self.lock = lock
    self.act = act
    watchLock()
  }

  /// What VoiceOver reads in the menu bar names no transfer while Swirl is locked, as the card shows none then.
  private func watchLock() {
    withObservationTracking { _ = lock.isLocked } onChange: { [weak self] in
      Task { @MainActor in
        self?.describe()
        self?.watchLock()
      }
    }
  }

  func update(_ active: ActiveTransfers, uploadRate: Double, isEnabled: Bool) {
    #if DEBUG
    if sample != nil { return }
    #endif
    local = (active, uploadRate, isEnabled)
    // Turned off, it goes, also while it follows a server.
    guard isEnabled else { return remove() }
    // What's shown is the server's, while the app knows what it does. Turned on again, it shows that at once.
    if let following, following.isCurrent {
      if item == nil { apply(following.active, uploadRate: following.uploadRate, isEnabled: true) }
      return
    }
    set(\.server, nil)
    set(\.mayControl, true)
    serverShown = nil
    apply(active, uploadRate: uploadRate, isEnabled: isEnabled)
  }

  /// Follows the paired server that's shown, or nothing with nil. Once its connection isn't current, it shows nothing of it rather
  /// than numbers that nobody updates: this Mac's own transfers again, or nothing at all.
  func follow(_ server: ServerWidgets.Followed?, isEnabled: Bool) {
    #if DEBUG
    if sample != nil { return }
    #endif
    following = server
    guard let server, server.isCurrent else {
      set(\.server, nil)
      set(\.mayControl, true)
      serverShown = nil
      if let local { apply(local.active, uploadRate: local.uploadRate, isEnabled: local.isEnabled) } else { apply(ActiveTransfers([]), uploadRate: 0, isEnabled: isEnabled) }
      return
    }
    set(\.server, server.name)
    set(\.mayControl, server.mayControl)
    serverShown = server.server
    apply(server.active, uploadRate: server.uploadRate, isEnabled: isEnabled)
  }

  private func apply(_ active: ActiveTransfers, uploadRate: Double, isEnabled: Bool) {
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
    pill = nil
    shield?.close()
    shield = nil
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
      let pill = LiveActivityHost(rootView: LiveActivityPill(model: model), clicked: { [weak self] in self?.toggle() }) { [weak self] isOver in
        self?.model.isPointedAt = isOver
      }
      pill.sizingOptions = .intrinsicContentSize
      pill.onResize = { [weak self, weak item, weak pill] width in
        guard let item, let pill, abs(item.length - width) > 0.5 else { return }
        pill.setFrameSize(NSSize(width: width, height: NSStatusBar.system.thickness))
        item.length = width
        self?.shield?.follow()
      }
      pill.setFrameSize(NSSize(width: max(pill.intrinsicContentSize.width, 1), height: NSStatusBar.system.thickness))
      // Its own view rather than the item's button, which would light up when it's clicked.
      item.view = pill
      item.length = pill.frame.width
      self.pill = pill
      shield = LiveActivityShield(over: pill, clicked: { [weak self] in self?.toggle() }) { [weak self] isOver in self?.model.isPointedAt = isOver }
    }
    describe()
  }

  private func describe() {
    let state: String = switch model.phase {
    case .paused: String(localized: "Paused")
    case .done: String(localized: "Done")
    case .moving: model.isUploading ? "↑ " + Format.rate(model.uploadRate, idle: Format.zeroRate) : model.progress.map { Format.percent($0) } ?? String(localized: "Preparing…")
    }
    // While Swirl is locked, only how far it is: the names are covered.
    let what = lock.isLocked ? "" : (model.server.map { $0 + ", " } ?? "") + model.title + ", "
    pill?.setAccessibilityValue(what + state)
  }

  // MARK: Card

  private func toggle() {
    if model.isOpen { close() } else if ProcessInfo.processInfo.systemUptime - lastClosing > 0.3 { open() }
  }

  private func open() {
    // The window is a little larger than the pill, and all of it can be clicked.
    guard let window = pill?.window, let screen = window.screen ?? NSScreen.main else { return }
    let card = LiveActivityCard(model: model, lock: lock) { [weak self] action in
      guard let self else { return }
      // With what the card shows at the click, so that its buttons act on those transfers, also if the window shows another place.
      self.act(action, serverShown)
      if action == .open { close() }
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

/// The pill in the menu bar: it opens and closes its card, and notices the pointer.
private final class LiveActivityHost: NSHostingView<LiveActivityPill> {
  private let clicked: () -> Void
  private let pointed: (Bool) -> Void
  var onResize: ((CGFloat) -> Void)?

  init(rootView: LiveActivityPill, clicked: @escaping () -> Void, pointed: @escaping (Bool) -> Void) {
    self.clicked = clicked
    self.pointed = pointed
    super.init(rootView: rootView)
    addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    // One button for VoiceOver, as the item's own would be.
    setAccessibilityElement(true)
    setAccessibilityRole(.button)
    setAccessibilityLabel(String(localized: "Live Activity"))
  }

  required init(rootView: LiveActivityPill) { fatalError("Made in code only") }
  required init?(coder: NSCoder) { fatalError("Made in code only") }

  override func hitTest(_ point: NSPoint) -> NSView? { super.hitTest(point) == nil ? nil : self }
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
  override func mouseDown(with event: NSEvent) { clicked() }
  override func rightMouseDown(with event: NSEvent) { clicked() }
  override func accessibilityChildren() -> [Any]? { [] }
  override func accessibilityPerformPress() -> Bool {
    clicked()
    return true
  }
  override func mouseEntered(with event: NSEvent) { pointed(true) }
  override func mouseExited(with event: NSEvent) { pointed(false) }
  override func invalidateIntrinsicContentSize() {
    super.invalidateIntrinsicContentSize()
    let width = intrinsicContentSize.width
    if width > 0 { onResize?(width) }
  }
}

/// An invisible window exactly over the pill that takes its clicks. The menu bar belongs to another process, which puts a light
/// behind every item it sees pressed, also one with a view of its own, and offers no way to turn that off. It would show around
/// the pill for as long as its card is open. On the menu bars of other displays, the pill itself takes the clicks.
private final class LiveActivityShield: NSPanel {
  private weak var pill: NSView?
  private var observers: [any NSObjectProtocol] = []

  init(over pill: NSView, clicked: @escaping () -> Void, pointed: @escaping (Bool) -> Void) {
    self.pill = pill
    super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
    isReleasedWhenClosed = false
    // Above the menu bar and its items, and below every menu.
    level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1)
    backgroundColor = .clear
    isOpaque = false
    hasShadow = false
    // Clear windows let clicks through unless they're asked not to.
    ignoresMouseEvents = false
    collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
    setAccessibilityElement(false)
    contentView = Catcher(clicked: clicked, pointed: pointed)
    for name in [NSWindow.didMoveNotification, NSWindow.didResizeNotification, NSWindow.didChangeOcclusionStateNotification, NSWindow.didChangeScreenNotification] {
      observers.append(
        NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
          let id = (note.object as? NSWindow).map(ObjectIdentifier.init)
          MainActor.assumeIsolated {
            guard let self, let window = self.pill?.window, id == ObjectIdentifier(window) else { return }
            self.follow()
          }
        })
    }
    observers.append(
      NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
        MainActor.assumeIsolated { self?.follow() }
      })
    // The item gets its place in the menu bar a moment after it's made.
    Task { [weak self] in
      for _ in 0..<10 {
        self?.follow()
        try? await Task.sleep(for: .milliseconds(200))
      }
    }
  }

  override var canBecomeKey: Bool { false }

  /// Goes where the pill is, and away while the menu bar doesn't show it.
  func follow() {
    guard let window = pill?.window, window.occlusionState.contains(.visible), let screen = window.screen, screen.frame.contains(window.frame) else {
      if isVisible { orderOut(nil) }
      return
    }
    if frame != window.frame { setFrame(window.frame, display: false) }
    if !isVisible { orderFrontRegardless() }
  }

  override func close() {
    observers.forEach(NotificationCenter.default.removeObserver)
    observers = []
    super.close()
  }

  private final class Catcher: NSView {
    private let clicked: () -> Void
    private let pointed: (Bool) -> Void

    init(clicked: @escaping () -> Void, pointed: @escaping (Bool) -> Void) {
      self.clicked = clicked
      self.pointed = pointed
      super.init(frame: .zero)
      addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }

    required init?(coder: NSCoder) { fatalError("Made in code only") }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) { clicked() }
    override func rightMouseDown(with event: NSEvent) { clicked() }
    override func mouseEntered(with event: NSEvent) { pointed(true) }
    override func mouseExited(with event: NSEvent) { pointed(false) }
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
    // Right below the pill, whose window is three points taller than it at the bottom: that's the gap between them.
    setFrame(NSRect(x: x, y: pill.minY + Self.margin - height, width: width, height: height), display: false)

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
