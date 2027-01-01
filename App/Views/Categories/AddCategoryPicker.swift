import SwiftUI
import TorrentEngine

/// The category in the add sheets: what the rules suggest, which the person can change. Until they choose a place or
/// files themselves, the category's place and the files it leaves out follow the choice, and so do the priority and how it
/// starts when the category has its own, which win anyway.
struct AddCategoryPicker: View {
  @Environment(TorrentStore.self) private var store
  @Environment(AppSettings.self) private var settings
  @Binding var choice: CategoryChoice
  let suggestion: CategoryDecision
  /// Several links, which the rules decide one by one.
  var isForMany = false
  @Binding var location: SaveLocation
  @Binding var placeIsChosen: Bool
  /// A torrent file's, whose files a category can leave out.
  var info: TorrentInfo?
  @Binding var skipped: Set<Int>
  @Binding var priority: TransferPriority
  @Binding var startNow: Bool
  @Binding var sequential: Bool
  /// What the category set last, to tell the person's own changes apart.
  @State private var placed: SaveLocation?
  @State private var left: Set<Int>?
  @State private var filesAreChosen = false
  /// Which of the sheet's choices the category set, to put back when another category doesn't have them.
  @State private var setsPriority = false
  @State private var setsPaused = false
  @State private var setsSequential = false

  /// The category that's chosen, by its ID.
  static func chosen(_ choice: CategoryChoice, _ suggestion: CategoryDecision) -> String? {
    switch choice {
    case .automatic: if case .category(let id) = suggestion { id } else { nil }
    case .noCategory: nil
    case .category(let id): id
    }
  }

  /// What the chosen category decides itself, so the sheet's own controls for it are off.
  struct Locks {
    var place = false
    var priority = false
    var start = false
    var sequential = false
  }

  @MainActor
  static func locks(_ choice: CategoryChoice, _ suggestion: CategoryDecision, _ categories: CategoryStore) -> Locks {
    guard let category = categories.category(chosen(choice, suggestion)) else { return Locks() }
    return Locks(
      place: category.place != nil || category.unfinishedFolder != nil, priority: category.priority != nil, start: category.startsPaused == true,
      sequential: category.sequential != nil)
  }

  private var automaticTitle: String {
    if isForMany { return String(localized: "Automatic, by the rules") }
    switch suggestion {
    case .category(let id): return String(localized: "Automatic: \(store.categories.category(id)?.name ?? "")")
    case .noCategory: return String(localized: "Automatic: None")
    case .undecided: return String(localized: "Automatic, once its files are known")
    }
  }

  var body: some View {
    let categories = store.categories
    if !categories.categories.isEmpty {
      Picker("Category", selection: $choice) {
        Text(automaticTitle).tag(CategoryChoice.automatic)
        Text("None").tag(CategoryChoice.noCategory)
        Divider()
        ForEach(categories.categories) { category in
          Label { Text(category.name) } icon: { Image(nsImage: CategoryEditor.swatch(category.colour)) }.tag(CategoryChoice.category(category.id))
        }
      }
      .help("The rules in Settings › Categories suggest one. A category you choose here wins.")
      // After the sheet put in its own defaults when it appeared.
      .task { follow() }
      .onChange(of: choice) { follow() }
      .onChange(of: suggestion) { follow() }
      .onChange(of: location) { if placed != nil, location != placed { placeIsChosen = true } }
      .onChange(of: skipped) { if left != nil, skipped != left { filesAreChosen = true } }
      if let category = categories.category(Self.chosen(choice, suggestion)), !placeIsChosen, category.place != nil || category.unfinishedFolder != nil {
        Text("“\(category.name)” decides where it goes. Choose another place to keep it there.")
          .font(.callout)
          .foregroundStyle(.secondary)
      }
    }
  }

  private func follow() {
    let category = store.categories.category(Self.chosen(choice, suggestion))
    if !placeIsChosen {
      let place = store.categories.place(of: category?.id) ?? settings.downloadLocation
      placed = place
      if location != place { location = place }
    }
    if let info, !filesAreChosen {
      let files = store.categories.skippedFiles(of: info, category: category?.id)
      left = files
      if skipped != files { skipped = files }
    }
    if let value = category?.priority {
      priority = value
      setsPriority = true
    } else if setsPriority {
      priority = .normal
      setsPriority = false
    }
    if category?.startsPaused == true {
      startNow = false
      setsPaused = true
    } else if setsPaused {
      startNow = settings.startAutomatically
      setsPaused = false
    }
    if let value = category?.sequential {
      sequential = value
      setsSequential = true
    } else if setsSequential {
      sequential = false
      setsSequential = false
    }
  }
}
