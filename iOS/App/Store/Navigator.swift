import CloudStorage
import Observation
import SwiftUI
import TorrentEngine

/// The five places on a phone.
enum AppTab: String, CaseIterable, Identifiable {
  case transfers, media, cloud, feeds, settings

  var id: String { rawValue }

  var title: String {
    switch self {
    case .transfers: String(localized: "Transfers")
    case .media: String(localized: "Downloads")
    case .cloud: String(localized: "Cloud")
    case .feeds: String(localized: "Feeds")
    case .settings: String(localized: "Settings")
    }
  }

  var symbol: String {
    switch self {
    case .transfers: "arrow.up.arrow.down"
    case .media: "arrow.down.circle"
    case .cloud: "externaldrive.badge.icloud"
    case .feeds: "dot.radiowaves.up.forward"
    case .settings: "gearshape"
    }
  }
}

/// Anywhere the tab bar or the iPad's sidebar can lead. The sidebar has the same entries as on the Mac.
enum Place: Hashable {
  case tab(AppTab)
  case list(SidebarItem)
}

/// Where the person is, and what's open on top of it.
@Observable
@MainActor
final class Navigator {
  var place: Place = .tab(.transfers)

  /// On an iPad with enough room.
  var hasSidebar = false
  /// On the inner display of a phone that folds: a transfer opens beside the list there. Closed, it has a page of its own.
  var opensBeside = false
  /// A link's format and quality are being chosen on the video page.
  var isComposing = false
  /// The queue is being put in order.
  var isReordering = false

  /// Pages opened from the transfers list.
  var transfers: [TorrentID] = []
  var cloud: [CloudLocation] = []
  /// The rules and the history, opened from the feeds.
  var feeds: [FeedPage] = []
  var settings: [SettingsPage] = []
  /// Which part of a transfer shows first, and the one that was looked at last.
  var section: DetailSection = .general

  // Choosing several transfers.
  private(set) var isSelecting = false
  var selected: Set<TorrentID> = []

  var isAdding = false
  var showsOverview = false
  /// The capsule it was opened from.
  @ObservationIgnored var overviewSource: UUID?
  var showsFilters = false
  var showsHelp = false
  #if DEBUG
  var showsWidgetGallery = false
  #endif
  var isPickingTorrent = false
  var player: StreamRequest?
  /// Something to say briefly, such as that a link was copied.
  private(set) var toast: Toast?
  @ObservationIgnored private var toastTask: Task<Void, Never>?

  struct Toast: Equatable, Identifiable {
    let id = UUID()
    var text: String
    var symbol: String
    /// A button in it, such as Undo.
    var action: Action?
    /// It stays until something else is said or it's pushed away, such as while many transfers move.
    var lasts = false

    struct Action: Equatable {
      let id = UUID()
      var title: String
      /// Such as ⌘Z for Undo, on a keyboard.
      var key: KeyboardShortcut?
      var run: @MainActor () -> Void

      static func == (a: Action, b: Action) -> Bool { a.id == b.id }
    }
  }

  func open(_ tab: AppTab) { place = .tab(tab) }

  func show(_ id: TorrentID, section: DetailSection = .general) {
    self.section = section
    open(.transfers)
    transfers = [id]
  }

  func startSelecting(with id: TorrentID? = nil) {
    Motion.run {
      isSelecting = true
      if let id { selected.insert(id) }
    }
  }

  func stopSelecting() {
    Motion.run {
      isSelecting = false
      selected = []
    }
  }

  @discardableResult
  func say(_ text: String, symbol: String, action: Toast.Action? = nil, lasts: Bool = false) -> UUID {
    let toast = Toast(text: text, symbol: symbol, action: action, lasts: lasts)
    Motion.run { self.toast = toast }
    UIAccessibility.post(notification: .announcement, argument: text)
    holdToast(false)
    return toast.id
  }

  /// New words for what's being said, such as how far something got. Nothing changes once something else is said.
  func update(_ id: UUID, text: String) {
    guard toast?.id == id, toast?.text != text else { return }
    toast?.text = text
  }

  /// It doesn't leave by itself while a finger is on it.
  func holdToast(_ isHeld: Bool) {
    toastTask?.cancel()
    guard !isHeld, let toast, !toast.lasts else { return }
    toastTask = Task {
      // Longer words take longer to read, and a button longer to reach.
      try? await Task.sleep(for: .seconds(max(2 + Double(toast.text.count) * 0.03, toast.action == nil ? 0 : 6)))
      if !Task.isCancelled { dismissToast() }
    }
  }

  func dismissToast() {
    toastTask?.cancel()
    Motion.run { toast = nil }
  }
}
