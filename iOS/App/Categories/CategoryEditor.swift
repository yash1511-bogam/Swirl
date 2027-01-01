import CloudStorage
import SwiftUI
import TorrentEngine
import UniformTypeIdentifiers

/// Everything about one category. Changes apply at once to what's added from then on; "Apply to Its Transfers" gives
/// them to the ones in it already, with progress and undo.
struct CategoryEditor: View {
  @Environment(TorrentStore.self) private var store
  @Environment(CloudStore.self) private var cloud
  @Environment(Navigator.self) private var navigator
  @Environment(\.dismiss) private var dismiss
  @State private var category: TransferCategory
  @State private var isRemoving = false
  @State private var picksUnpackFolder = false
  /// Set while the category is a paired server's (ServerFolders.swift).
  @Environment(\.serverFolders) private var serverFolders

  init(category: TransferCategory) { _category = State(initialValue: category) }

  var body: some View {
    SettingsForm {
      nameSection
      placeSection
      speedSection
      goalsSection
      addingSection
      queueSection
      skipSection
      NamingSection(category: $category)
      afterwardsSection
      applySection
      Section {
        Button("Remove Category", role: .destructive) { isRemoving = true }
      }
    }
    .navigationTitle(category.name.trimmingCharacters(in: .whitespaces).isEmpty ? String(localized: "Category") : category.name)
    .navigationBarTitleDisplayMode(.inline)
    .onChange(of: category) { _, new in save(new) }
    .alert(String(localized: "Remove “\(category.name)”?"), isPresented: $isRemoving) {
      Button("Remove", role: .destructive) {
        store.removeCategory(category.id)
        dismiss()
      }
      Button("Cancel", role: .cancel) {}
    } message: {
      Text("Its rules go too. Its transfers and their files stay where they are, without a category.")
    }
  }

  /// Saves what's there, but never a category that was removed meanwhile, nor an empty name.
  private func save(_ new: TransferCategory) {
    let categories = store.shownCategories
    guard let stored = categories.category(new.id) else { return }
    var saved = new
    if saved.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { saved.name = stored.name }
    if saved != stored { categories.save(saved) }
  }

  private var isNameTaken: Bool {
    store.shownCategories.category(named: category.name).map { $0.id != category.id } ?? false
  }

  // MARK: Sections

  private var nameSection: some View {
    Section {
      TextField("Name", text: $category.name, prompt: Text("Films")).submitLabel(.done)
      ColourChoice(colour: $category.colour)
    } footer: {
      if category.name.trimmingCharacters(in: .whitespaces).isEmpty {
        Text("A category needs a name.")
      } else if isNameTaken {
        Text("Another category has this name.")
      }
    }
  }

  private var placeSection: some View {
    Section {
      CategoryPlaceRow(place: $category.place)
      if category.place?.cloud == nil {
        FolderChoiceRow(title: "Unfinished Files", none: String(localized: "Usual Place"), path: $category.unfinishedFolder)
      }
    } header: {
      Text("Where It Goes")
    } footer: {
      if category.place?.cloud != nil {
        Text("Files go straight to the cloud without being saved on this device.")
      } else {
        Text("Unfinished files can wait in a folder of their own, and move to the finished ones once they’re done.")
      }
    }
  }

  private var speedSection: some View {
    Section {
      Toggle("Limit download speed", isOn: isLimited(\.downloadLimit).animation(Motion.considerate(Motion.regular)))
      if category.downloadLimit != nil { KilobyteRow(title: "Download Limit", value: kilobytes(\.downloadLimit)) }
      Toggle("Limit upload speed", isOn: isLimited(\.uploadLimit).animation(Motion.considerate(Motion.regular)))
      if category.uploadLimit != nil { KilobyteRow(title: "Upload Limit", value: kilobytes(\.uploadLimit)) }
    } header: {
      Text("Speed")
    } footer: {
      Text("For each transfer in it.")
    }
  }

  private var goalsSection: some View {
    Section {
      Toggle(
        "Own seeding goals",
        isOn: Binding { category.seeding != nil } set: { category.seeding = $0 ? SeedingGoals(ratio: 2) : nil }.animation(Motion.considerate(Motion.regular)))
      if let goals = category.seeding {
        Toggle("Stop Seeding at Ratio", isOn: Binding { goals.ratio != nil } set: { category.seeding?.ratio = $0 ? 2 : nil })
        if let ratio = goals.ratio {
          Stepper(value: Binding { ratio } set: { category.seeding?.ratio = $0 }.felt, in: 0.1...20, step: 0.1) {
            LabeledContent("Ratio", value: ratio.formatted(.number.precision(.fractionLength(1...2))))
          }
        }
        Toggle("Stop Seeding After a Time", isOn: Binding { goals.minutes != nil } set: { category.seeding?.minutes = $0 ? 24 * 60 : nil })
        if let minutes = goals.minutes {
          Stepper("\(max(minutes / 60, 1)) hours", value: Binding { max(minutes / 60, 1) } set: { category.seeding?.minutes = $0 * 60 }.felt, in: 1...720)
        }
      }
      Picker("At the Goal", selection: $category.whenGoalReached) {
        ForEach(GoalAction.allCases, id: \.self) { Text($0.title).tag($0) }
      }
    } header: {
      Text("Seeding Goals")
    } footer: {
      if category.whenGoalReached == .removeWithFiles {
        Text("Where the place has Recently Deleted, the files go there. Elsewhere they’re deleted.")
      } else if category.seeding == nil {
        Text("Without goals of its own, the ones in Queue apply.")
      }
    }
  }

  private var addingSection: some View {
    Section {
      Picker("Priority", selection: Binding { category.priority ?? .normal } set: { category.priority = $0 == .normal ? nil : $0 }) {
        ForEach(TransferPriority.ordered) { Label($0.title, systemImage: $0.symbol).tag($0) }
      }
      Toggle("Add paused", isOn: Binding { category.startsPaused == true } set: { category.startsPaused = $0 ? true : nil })
      Toggle("Download sequentially", isOn: Binding { category.sequential == true } set: { category.sequential = $0 ? true : nil })
    } header: {
      Text("When It’s Added")
    }
  }

  private var queueSection: some View {
    Section {
      Toggle("Limit active downloads", isOn: isCounted(\.maxActiveDownloads, start: 2).animation(Motion.considerate(Motion.regular)))
      if let value = category.queue.maxActiveDownloads {
        NumberRow(title: "Active downloads", value: Binding { value } set: { category.queue.maxActiveDownloads = $0 }, range: 1...50)
      }
      Toggle("Limit active seeds", isOn: isCounted(\.maxActiveSeeds, start: 2).animation(Motion.considerate(Motion.regular)))
      if let value = category.queue.maxActiveSeeds {
        NumberRow(title: "Active seeds", value: Binding { value } set: { category.queue.maxActiveSeeds = $0 }, range: 1...100)
      }
    } header: {
      Text("Queue")
    } footer: {
      Text("At most this many of its transfers at the same time, within the limits in Queue.")
    }
  }

  private var skipSection: some View {
    Section {
      Toggle(
        "Own files to leave out",
        isOn: Binding { category.skip != nil } set: { category.skip = $0 ? store.shownCategories.all.skip : nil }.animation(Motion.considerate(Motion.regular)))
      if category.skip != nil { SkipRulesFields(rules: Binding { category.skip ?? FileSkipRules() } set: { category.skip = $0 }) }
    } header: {
      Text("Files to Leave Out")
    } footer: {
      Text("Without its own, the ones on the Categories page apply.")
    }
  }

  private enum Unpacking: Hashable { case off, beside, folder }

  private var afterwardsSection: some View {
    Section {
      Picker("Unpack archives", selection: unpacking) {
        Text("Don’t Unpack").tag(Unpacking.off)
        Text("Beside the Archive").tag(Unpacking.beside)
        Text(unpackFolderName ?? String(localized: "Into a Folder…")).tag(Unpacking.folder)
      }
      .fileImporter(isPresented: Binding(get: { picksUnpackFolder && serverFolders == nil }, set: { picksUnpackFolder = $0 }), allowedContentTypes: [.folder]) {
        result in
        guard case .success(let url) = result else { return }
        FolderAccess.remember(url)
        category.afterwards.unpack = .folder(url.path)
      }
      .serverFolderPrompt(
        isPresented: Binding(get: { picksUnpackFolder && serverFolders != nil }, set: { picksUnpackFolder = $0 }), folders: serverFolders, start: unpackFolder
      ) { category.afterwards.unpack = .folder($0) }
      if !cloud.places.isEmpty || category.afterwards.copyToCloud != nil {
        CloudChoiceRow(title: "Copy to the Cloud", none: String(localized: "Don’t Copy"), text: $category.afterwards.copyToCloud)
      }
      Toggle("Notify when it’s done", isOn: $category.afterwards.notifies)
      LabeledContent("Run a Shortcut") {
        TextField(
          "Run a Shortcut", text: Binding { category.afterwards.automation ?? "" } set: { category.afterwards.automation = $0.isEmpty ? nil : String($0.prefix(200)) },
          prompt: Text("Shortcut’s name")
        )
        .multilineTextAlignment(.trailing)
        .autocorrectionDisabled()
      }
    } header: {
      Text("When It’s Finished")
    } footer: {
      Text(
        "In this order: its name, its place, unpacking, the copy, then the notification and the Shortcut. iOS lets Swirl start a Shortcut only while Swirl is open, so it waits until then. Archives are unpacked with limits on their size, their number of files and paths that lead outside. Swirl never runs programs that come with a torrent."
      )
    }
  }

  @ViewBuilder private var applySection: some View {
    let members = store.torrents.filter { $0.category == category.id }.map(\.id)
    if !members.isEmpty {
      Section {
        Button("Apply to Its Transfers", systemImage: "arrow.triangle.2.circlepath") {
          CategoryMoves.move(members, to: category, store: store, navigator: navigator)
        }
      } footer: {
        Text("Transfers in it: \(members.count). They get its place, limits, goals and priority now, and their files move along. You can undo it.")
      }
    }
  }

  // MARK: Values

  private var unpacking: Binding<Unpacking> {
    Binding {
      switch category.afterwards.unpack {
      case nil: .off
      case .besideArchive?: .beside
      case .folder?: .folder
      }
    } set: { choice in
      switch choice {
      case .off: category.afterwards.unpack = nil
      case .beside: category.afterwards.unpack = .besideArchive
      // Until a folder is chosen, it stays as it was.
      case .folder: picksUnpackFolder = true
      }
    }
  }

  private var unpackFolder: String? {
    guard case .folder(let path)? = category.afterwards.unpack else { return nil }
    return path
  }

  private var unpackFolderName: String? {
    guard case .folder(let path)? = category.afterwards.unpack else { return nil }
    return FilesApp.name(of: URL(filePath: path, directoryHint: .isDirectory))
  }

  private func isLimited(_ key: WritableKeyPath<TransferCategory, Int?>) -> Binding<Bool> {
    Binding { category[keyPath: key] != nil } set: { category[keyPath: key] = $0 ? category[keyPath: key] ?? 1_024_000 : nil }
  }

  /// Kilobytes per second, which the engine keeps as bytes.
  private func kilobytes(_ key: WritableKeyPath<TransferCategory, Int?>) -> Binding<Int> {
    Binding { (category[keyPath: key] ?? 1_024_000) / 1024 } set: { category[keyPath: key] = min(max($0, 1), 10_000_000) * 1024 }
  }

  private func isCounted(_ key: WritableKeyPath<CategoryQueueRules, Int?>, start: Int) -> Binding<Bool> {
    Binding { category.queue[keyPath: key] != nil } set: { category.queue[keyPath: key] = $0 ? category.queue[keyPath: key] ?? start : nil }
  }
}

/// The colours a category can have, as round buttons.
private struct ColourChoice: View {
  @Binding var colour: CategoryColour

  var body: some View {
    FlowLayout(spacing: 0) {
      ForEach(CategoryColour.allCases, id: \.self) { choice in
        Button {
          Haptics.play(.tick)
          colour = choice
        } label: {
          CategoryDot(colour: choice, size: 26)
            .overlay {
              if choice == colour {
                Image(systemName: "checkmark").font(.caption.weight(.bold)).foregroundStyle(choice == .plain ? AnyShapeStyle(.primary) : AnyShapeStyle(.white))
              }
            }
            .frame(width: Metrics.touch, height: Metrics.touch)
            .contentShape(.rect)
        }
        .buttonStyle(.pressSmall)
        .accessibilityLabel(choice.name)
        .accessibilityAddTraits(choice == colour ? .isSelected : [])
      }
    }
    .accessibilityElement(children: .contain)
    .accessibilityLabel("Color")
  }
}

/// The name a finished transfer gets, with the parts a pattern can have and what it would make of the transfers there are.
private struct NamingSection: View {
  @Environment(TorrentStore.self) private var store
  @Binding var category: TransferCategory
  @State private var previews: [String] = []

  var body: some View {
    let pattern = category.naming ?? ""
    Section {
      TextField(
        "Pattern", text: Binding { category.naming ?? "" } set: { category.naming = $0.isEmpty ? nil : String($0.prefix(512)) },
        prompt: Text(verbatim: "{name} ({year})")
      )
      .font(.body.monospaced())
      .textInputAutocapitalization(.never)
      .autocorrectionDisabled()
      FlowLayout(spacing: 8) {
        ForEach(NamePattern.Token.allCases, id: \.self) { token in
          ChoiceChip(title: token.text, isOn: false, isOnCard: true) { category.naming = String((pattern + token.text).prefix(512)) }
            .accessibilityLabel(token.title)
            .accessibilityHint("Adds it to the pattern")
        }
      }
      if !pattern.isEmpty {
        let unknown = NamePattern(pattern).unknownTokens
        if !unknown.isEmpty {
          NoticeLabel(text: String(localized: "Swirl doesn’t know \(unknown.map { "{\($0)}" }.joined(separator: ", ")), which stays as it’s written."))
        }
        ForEach(shown, id: \.self) { name in
          Label { Text(verbatim: name).font(.footnote.monospaced()).foregroundStyle(.secondary) } icon: { Image(systemName: "arrow.turn.down.right") }
        }
      }
    } header: {
      Text("Name When Finished")
    } footer: {
      Text("Each / makes a folder. A file that’s there already is never replaced: the new one gets a number. Without a pattern, the name stays.")
    }
    .task(id: pattern) { await refresh(pattern) }
  }

  /// The transfers' names, or an example where there are none.
  private var shown: [String] {
    if !previews.isEmpty { return previews }
    let example = NamePattern.Values(
      name: String(localized: "Holiday Film.mkv"), category: category.name, trackerHosts: ["tracker.example.org"], finished: .now, added: .now, isFile: true)
    guard let made = NamePattern(category.naming ?? "").render(example) else { return [String(localized: "The name stays as it is.")] }
    return [(made.folders + [made.name]).joined(separator: "/")]
  }

  private func refresh(_ pattern: String) async {
    guard !pattern.isEmpty else { return previews = [] }
    try? await Task.sleep(for: .milliseconds(250))
    guard !Task.isCancelled else { return }
    let members = store.torrents.filter { $0.category == category.id && $0.hasMetadata }
    let ids = Array((members.isEmpty ? store.torrents.filter(\.hasMetadata) : members).prefix(3).map(\.id))
    let names = await store.shownCategories.namePreview(pattern, for: ids, category: category.id)
    guard !Task.isCancelled else { return }
    previews = ids.compactMap { names[$0] }
  }
}
