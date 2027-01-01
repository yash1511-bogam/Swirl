import SwiftUI
import TorrentEngine

/// A transfer's category in the inspector's General tab, and what its category does now that it's finished: renaming,
/// moving, unpacking or copying, and what went wrong with it.
struct InspectorCategoryRows: View {
  @Environment(TorrentStore.self) private var store
  @Environment(\.undoManager) private var undoManager
  let torrent: TorrentSnapshot

  var body: some View {
    let categories = store.shownCategories
    let current = categories.category(torrent.category)
    Picker("Category", selection: Binding(get: { current?.id }, set: { assign($0) })) {
      Text("None").tag(String?.none)
      ForEach(categories.categories) { category in
        Label { Text(category.name) } icon: { Image(nsImage: CategoryEditor.swatch(category.colour)) }.tag(String?.some(category.id))
      }
    }
    .disabled(categories.categories.isEmpty && current == nil)
    if let current, hasSettings(current) {
      LabeledContent("Its place and settings") {
        Button("Apply") {
          let id = torrent.id
          let category = current.id
          CategoryBatches.run(String(localized: "Use Category Settings"), undoManager, categories) {
            await $0.assign([id], to: category, appliesSettings: true)
          }
        }
        .help("Moves the files to the category’s place, and uses its limits, seeding goals and priority.")
      }
    }
    if let status = torrent.afterwards {
      if status.step != nil, let text = CategoryStore.describe(status) {
        LabeledContent("Finishing") {
          HStack(spacing: 6) {
            if let progress = status.progress {
              ProgressView(value: progress).frame(width: 60).accessibilityHidden(true)
            } else if !status.isWaiting {
              ProgressView().controlSize(.small).accessibilityHidden(true)
            }
            Text(text).foregroundStyle(.secondary).lineLimit(2)
          }
        }
        .accessibilityElement(children: .combine)
      }
      ForEach(status.problems, id: \.self) { ProblemLabel(text: $0, isWarning: true) }
      if !status.problems.isEmpty {
        if status.step == nil, !status.results.isEmpty {
          Text(status.results.joined(separator: "\n")).font(.caption).foregroundStyle(.secondary)
        }
        HStack {
          Spacer()
          Button("Dismiss") {
            let id = torrent.id
            Task { await categories.dismissProblems([id]) }
          }
        }
      }
    }
  }

  /// Whether putting it into its category again would change anything but the category.
  private func hasSettings(_ category: TransferCategory) -> Bool {
    let movesFiles = torrent.destination == nil && (category.place?.folder != nil || category.unfinishedFolder != nil)
    return movesFiles || category.downloadLimit != nil || category.uploadLimit != nil || category.seeding != nil || category.priority != nil
      || category.sequential != nil
  }

  private func assign(_ category: String?) {
    guard category != torrent.category else { return }
    let id = torrent.id
    let name = category.flatMap { store.shownCategories.category($0)?.name }
    CategoryBatches.run(name.map { String(localized: "Put in “\($0)”") } ?? String(localized: "Take Out of the Category"), undoManager, store.shownCategories) {
      await $0.assign([id], to: category)
    }
  }
}
