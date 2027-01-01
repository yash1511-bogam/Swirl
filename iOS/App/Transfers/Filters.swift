import SwiftUI
import TorrentEngine

/// The filters that have something in them, one tap away. Everything else is in the sheet at the end.
struct FilterBar: View {
  @Environment(TorrentStore.self) private var store
  @Environment(Navigator.self) private var navigator
  @Environment(\.horizontalSizeClass) private var sizeClass
  @Environment(\.isUnfolded) private var isUnfolded

  private var shown: [SidebarItem] {
    var items: [SidebarItem] = TransferFilter.allCases.filter { $0 == .all || (store.filterCounts[$0] ?? 0) > 0 }.map(SidebarItem.filter)
    // Categories that have transfers, next to the filters, as the Mac's sidebar has them.
    items += store.shownCategories.categories.filter { (store.shownCategories.counts[$0.id] ?? 0) > 0 }.map { SidebarItem.category($0.id) }
    if let current = store.sidebarSelection, current.isTransferList, !items.contains(current) { items.insert(current, at: 1) }
    return items
  }

  var body: some View {
    // The iPad's sidebar has them all. A phone's inner display has tabs like the outer one.
    if sizeClass != .regular || isUnfolded {
      ScrollViewReader { scroll in
        ScrollView(.horizontal) {
          HStack(spacing: 8) {
            ForEach(shown, id: \.self) { item in
              ChoiceChip(
                title: title(item), symbol: symbol(item), count: count(item), isOn: store.sidebarSelection == item
              ) {
                Motion.run { store.sidebarSelection = item }
              }
              .id(item)
            }
            Button {
              navigator.showsFilters = true
            } label: {
              Image(systemName: "line.3.horizontal.decrease")
                .font(.subheadline.weight(.semibold))
                .frame(width: 46, height: 36)
                .background(Color.cardFill, in: .capsule)
                .overlay { Capsule().strokeBorder(.primary.opacity(0.06), lineWidth: 0.75) }
                .padding(.vertical, 4)
            }
            .buttonStyle(.pressSmall)
            .accessibilityLabel("Filters")
          }
          .padding(.horizontal, Metrics.margin)
        }
        .scrollIndicators(.hidden)
        .endsBeforeRail(fades: true)
        .padding(.horizontal, -Metrics.margin)
        .onChange(of: store.sidebarSelection, initial: true) { _, new in if let new { withAnimation(Motion.considerate(Motion.regular)) { scroll.scrollTo(new, anchor: .center) } } }
      }
    }
  }

  private func title(_ item: SidebarItem) -> String {
    switch item {
    case .filter(.all): String(localized: "All")
    case .filter(let filter): filter.title
    case .label(let name): name
    case .category(let id): store.shownCategories.category(id)?.name ?? ""
    case .tracker(let host): host
    default: ""
    }
  }

  private func symbol(_ item: SidebarItem) -> String {
    switch item {
    case .filter(let filter): filter.systemImage
    case .label: "tag"
    case .category: "folder"
    default: "antenna.radiowaves.left.and.right"
    }
  }

  private func count(_ item: SidebarItem) -> Int? {
    switch item {
    case .filter(let filter): store.filterCounts[filter]
    case .label(let name): store.labels.first { $0.name == name }?.count
    case .category(let id): store.shownCategories.counts[id] ?? 0
    case .tracker(let host): store.trackers.first { $0.host == host }?.count
    default: nil
    }
  }
}

/// Every filter, label and tracker with how many transfers it has, as in the Mac's sidebar.
struct FilterSheet: View {
  @Environment(TorrentStore.self) private var store
  @Environment(\.dismiss) private var dismiss

  var body: some View {
    NavigationStack {
      List {
        Section("Transfers") {
          ForEach(TransferFilter.allCases) { row($0.title, $0.systemImage, store.filterCounts[$0] ?? 0, .filter($0)) }
        }
        if !store.shownCategories.categories.isEmpty {
          Section("Categories") {
            ForEach(store.shownCategories.categories) { row($0.name, "folder", store.shownCategories.counts[$0.id] ?? 0, .category($0.id)) }
          }
        }
        if !store.labels.isEmpty {
          Section("Labels") {
            ForEach(store.labels, id: \.name) { label in
              row(label.name, "tag", label.count, .label(label.name))
                .swipeActions {
                  Button("Remove", systemImage: "trash", role: .destructive) { removeLabel(label.name) }
                }
                .contextMenu {
                  Button("Remove Label from All Transfers", systemImage: "trash", role: .destructive) { removeLabel(label.name) }
                }
            }
          }
        }
        if !store.trackers.isEmpty {
          Section("Trackers") {
            ForEach(store.trackers, id: \.host) { row($0.host, "antenna.radiowaves.left.and.right", $0.count, .tracker($0.host)) }
          }
        }
      }
      .navigationTitle("Filters")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done", systemImage: "checkmark") { dismiss() } } }
      .barsOnTop()
    }
    .presentationDetents([.medium, .large])
  }

  private func row(_ title: String, _ symbol: String, _ count: Int, _ item: SidebarItem) -> some View {
    Button {
      Haptics.play(.tick)
      Motion.run { store.sidebarSelection = item }
      dismiss()
    } label: {
      HStack {
        Label { Text(title).foregroundStyle(Color.primary) } icon: { Image(systemName: symbol).foregroundStyle(.tint) }
        Spacer()
        Text(count.formatted()).monospacedDigit().foregroundStyle(Color.secondary)
        if store.sidebarSelection == item { Image(systemName: "checkmark").fontWeight(.semibold).foregroundStyle(.tint) }
      }
      .contentShape(.rect)
    }
    .accessibilityAddTraits(store.sidebarSelection == item ? .isSelected : [])
  }

  private func removeLabel(_ name: String) {
    store.setLabels(store.torrents.filter { $0.labels.contains(name) }.map(\.id), adding: nil, removing: name)
    if store.sidebarSelection == .label(name) { store.sidebarSelection = .filter(.all) }
  }
}
