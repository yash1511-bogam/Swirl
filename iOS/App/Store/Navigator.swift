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
    case .media: String(localized: "Video & Audio")
    case .cloud: String(localized: "Cloud")
    case .feeds: String(localized: "Feeds")
    case .settings: String(localized: "Settings")
    }
  }

  var symbol: String {
    switch self {
    case .transfers: "arrow.up.arrow.down"
    case .media: "play.rectangle.on.rectangle"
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

  func say(_ text: String, symbol: String) {
    Motion.run { toast = Toast(text: text, symbol: symbol) }
    UIAccessibility.post(notification: .announcement, argument: text)
    holdToast(false)
  }

  /// It doesn't leave by itself while a finger is on it.
  func holdToast(_ isHeld: Bool) {
    toastTask?.cancel()
    guard !isHeld, let toast else { return }
    toastTask = Task {
      // Longer words take longer to read.
      try? await Task.sleep(for: .seconds(2 + Double(toast.text.count) * 0.03))
      if !Task.isCancelled { dismissToast() }
    }
  }

  func dismissToast() {
    toastTask?.cancel()
    Motion.run { toast = nil }
  }
}
