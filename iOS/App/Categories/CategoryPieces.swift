import CloudStorage
import SwiftUI
import TorrentEngine
import UniformTypeIdentifiers

/// Changes many transfers at once: their category, and with it their place, limits, goals and priority. A change that
/// takes a while says how far it got and can be stopped; once it's done, a toast offers to undo it, also with ⌘Z on a
/// keyboard. The last few stay on the Categories page, where they can be undone later.
@MainActor
enum CategoryMoves {
  /// Puts transfers into a category, with its place and settings, or takes them out of theirs with nil.
  static func move(_ ids: [TorrentID], to category: TransferCategory?, store: TorrentStore, navigator: Navigator) {
    guard !ids.isEmpty else { return }
    let categories = store.shownCategories
    let name = category?.name ?? ""
    Task {
      let batch = await categories.assign(ids, to: category?.id, appliesSettings: category != nil)
      let done = category == nil ? String(localized: "No Longer in a Category") : String(localized: "Moved to “\(name)”")
      await follow(batch, store: store, navigator: navigator, done: done) { status in
        category == nil
          ? String(localized: "Changing: \(status.done) of \(status.total)") : String(localized: "Moving to “\(name)”: \(status.done) of \(status.total)")
      }
    }
  }

  /// "Move Files To…": the files go to a folder on this device as one batch, which goes on after Swirl was closed, says how
  /// far it got, and can be undone like the others.
  static func moveFiles(_ ids: [TorrentID], to folder: URL, store: TorrentStore, navigator: Navigator) {
    guard !ids.isEmpty else { return }
    let name = FilesApp.name(of: folder)
    Task {
      let batch = await store.move(ids, to: folder)
      await following(batch, to: name, store: store, navigator: navigator)
    }
  }

  /// Says how far a move of files to the folder `name` got, and what came of it.
  static func following(_ batch: String, to name: String, store: TorrentStore, navigator: Navigator) async {
    guard !batch.isEmpty else { return }
    await follow(batch, store: store, navigator: navigator, done: String(localized: "Moved to “\(name)”")) { status in
      String(localized: "Moving to “\(name)”: \(status.done) of \(status.total)")
    }
  }

  /// Puts back what a batch changed, also where the files were.
  static func undo(_ batch: String, store: TorrentStore, navigator: Navigator) {
    let categories = store.shownCategories
    Task {
      await categories.undo(batch)
      // The batch that puts them back says which one it undoes. Its first word comes from the engine in a moment.
      let start = ContinuousClock.now
      while ContinuousClock.now - start < .seconds(10), !Task.isCancelled {
        if let undoing = categories.batches.last(where: { $0.undoes == batch }) {
          return await follow(undoing.id, store: store, navigator: navigator, done: String(localized: "Put back as before")) { status in
            String(localized: "Putting back: \(status.done) of \(status.total)")
          }
        }
        try? await Task.sleep(for: .milliseconds(200))
      }
    }
  }

  /// What a batch does, for what's said when some of it couldn't be done.
  enum Work { case moving, changing }

  /// Says how far a batch got while it takes long, and what came of it. Edit Transfers hands its batch over to this when its
  /// sheet is closed while the batch runs (EditTransfers.swift).
  static func follow(
    _ batch: String, store: TorrentStore, navigator: Navigator, done: String, work: Work = .moving, progress: (BatchStatus) -> String
  ) async {
    let categories = store.shownCategories
    let start = ContinuousClock.now
    var shown: UUID?
    while !Task.isCancelled {
      if let status = categories.batches.first(where: { $0.id == batch }) {
        if status.isFinished { return finished(status, store: store, navigator: navigator, done: done, work: work, shown: shown) }
        if let shown {
          navigator.update(shown, text: progress(status))
        } else if ContinuousClock.now - start > .milliseconds(500) {
          // Quick ones only say how they ended.
          let stop = Navigator.Toast.Action(title: String(localized: "Stop"), key: nil) { Task { await categories.cancel(batch) } }
          shown = navigator.say(progress(status), symbol: "folder", action: stop, lasts: true)
        }
      } else if shown != nil || ContinuousClock.now - start > .seconds(10) {
        // Gone from the engine's last few, or never told of: a toast that would stay goes.
        if shown != nil { navigator.say(done, symbol: "checkmark") }
        return
      }
      try? await Task.sleep(for: .milliseconds(250))
    }
  }

  private static func finished(_ status: BatchStatus, store: TorrentStore, navigator: Navigator, done: String, work: Work, shown: UUID?) {
    if !status.failures.isEmpty {
      // The alert is felt by itself.
      let lines = status.failures.sorted { $0.key < $1.key }.prefix(4).map { failure in
        CategoryWords.pair(store.torrents.first { $0.id.rawValue == failure.key }?.name ?? String(localized: "Transfer"), failure.value)
      }
      let count = status.failures.count
      store.presentedError = PresentedError(
        title: work == .moving ? String(localized: "Not Everything Was Moved") : String(localized: "Not Everything Was Changed"),
        message: ([work == .moving ? String(localized: "Not moved: \(count)") : String(localized: "Not changed: \(count)")] + lines).joined(separator: "\n"))
    } else {
      Haptics.play(.success)
    }
    let text = status.wasCancelled ? String(localized: "Stopped after \(status.done) of \(status.total)") : done
    guard status.canUndo, status.done > status.failures.count else {
      // Also in place of one that would stay.
      if status.failures.isEmpty || shown != nil { navigator.say(text, symbol: status.failures.isEmpty ? "checkmark" : "exclamationmark.triangle") }
      return
    }
    let action = Navigator.Toast.Action(title: String(localized: "Undo"), key: KeyboardShortcut("z", modifiers: .command)) {
      Haptics.play(.tick)
      CategoryMoves.undo(status.id, store: store, navigator: navigator)
    }
    navigator.say(text, symbol: "checkmark", action: action)
  }
}

/// The categories to move transfers to, in a menu. Without any, it leads to where they're made.
struct CategoryChoices: View {
  @Environment(TorrentStore.self) private var store
  @Environment(Navigator.self) private var navigator
  let ids: [TorrentID]

  var body: some View {
    let categories = store.shownCategories.categories
    let current = Set(store.torrents.filter { ids.contains($0.id) }.map(\.category))
    if categories.isEmpty {
      Button("Set Up Categories…", systemImage: "gearshape") {
        navigator.open(.settings)
        navigator.settings = [.categories]
      }
    } else {
      ForEach(categories) { category in
        Button(category.name, systemImage: current == [category.id] ? "checkmark" : "folder") {
          CategoryMoves.move(ids, to: category, store: store, navigator: navigator)
        }
      }
      Divider()
      Button("No Category", systemImage: "folder.badge.minus") { CategoryMoves.move(ids, to: nil, store: store, navigator: navigator) }
        .disabled(current == [nil])
    }
  }
}

/// "Move to Category", for one transfer or the ones chosen in the action capsule.
struct CategoryMenu: View {
  let ids: [TorrentID]

  var body: some View {
    Menu("Move to Category", systemImage: "folder") { CategoryChoices(ids: ids) }
  }
}

/// The category on a transfer's page, which can be changed there, and what it does now that the transfer is finished:
/// renaming, moving, unpacking, a copy, a Shortcut, or what went wrong with them.
struct TransferCategoryRow: View {
  @Environment(TorrentStore.self) private var store
  let torrent: TorrentSnapshot

  var body: some View {
    let categories = store.shownCategories
    let name = categories.category(torrent.category)?.name ?? String(localized: "None")
    VStack(alignment: .leading, spacing: 8) {
      ViewThatFits(in: .horizontal) {
        HStack {
          Text("Category")
          Spacer(minLength: 12)
          menu(name)
        }
        VStack(alignment: .leading, spacing: 4) {
          Text("Category")
          menu(name)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
      }
      if let status = torrent.afterwards, let words = CategoryStore.describe(status) { afterwards(status, words) }
    }
  }

  private func menu(_ name: String) -> some View {
    Menu {
      CategoryChoices(ids: [torrent.id])
    } label: {
      HStack(spacing: 4) {
        if let category = store.shownCategories.category(torrent.category) { CategoryDot(colour: category.colour, size: 10) }
        Text(name).lineLimit(1)
        Image(systemName: "chevron.up.chevron.down").imageScale(.small)
      }
      .contentShape(.rect.inset(by: -12))
    }
    .accessibilityLabel("Category")
    .accessibilityValue(name)
  }

  private func afterwards(_ status: AfterwardsStatus, _ words: String) -> some View {
    VStack(alignment: .leading, spacing: 4) {
      if status.step != nil {
        Label { Text(words) } icon: { Image(systemName: status.isWaiting ? "clock" : "gearshape.2") }
          .font(.footnote)
          .foregroundStyle(.secondary)
        if let progress = status.progress { ProgressView(value: progress).accessibilityLabel(words) }
      } else {
        Label { Text(words).fixedSize(horizontal: false, vertical: true) } icon: { Image(systemName: "exclamationmark.triangle.fill") }
          .font(.footnote)
          .foregroundStyle(.orange)
        Button("Dismiss") {
          Haptics.play(.tick)
          let categories = store.shownCategories, id = torrent.id
          Task { await categories.dismissProblems([id]) }
        }
        .font(.footnote.weight(.medium))
      }
    }
    .accessibilityElement(children: .contain)
  }
}

/// The category a new transfer goes into, with what the rules would choose. A category with a place of its own takes the
/// place along, until the person chooses one themselves.
struct CategoryChoiceRow: View {
  @Environment(TorrentStore.self) private var store
  @Environment(AppSettings.self) private var settings
  @Binding var options: AddOptions
  /// What the rules choose for it, or nil for several links that could each go elsewhere.
  let suggestion: CategoryDecision?

  private struct Follow: Equatable {
    var category: String?
    var isChosen: Bool
    var location: SaveLocation
  }

  var body: some View {
    // This device's own: a shown server's transfers are added in its own sheet (ServerScreens.swift), with its categories.
    let categories = store.categories
    if !categories.categories.isEmpty {
      Picker("Category", selection: $options.category) {
        Text(automatic).tag(CategoryChoice.automatic)
        Text("No Category").tag(CategoryChoice.noCategory)
        ForEach(categories.categories) { Text($0.name).tag(CategoryChoice.category($0.id)) }
      }
      .onChange(of: Follow(category: options.chosenCategory(given: suggestion), isChosen: options.placeIsChosen, location: options.location), initial: true) {
        _, follow in
        guard !follow.isChosen else { return }
        let wanted = categories.place(of: follow.category) ?? settings.downloadLocation
        if options.location != wanted { options.location = wanted }
      }
    }
  }

  private var automatic: String {
    switch suggestion {
    case .category(let id)?: String(localized: "By the rules: \(store.categories.category(id)?.name ?? String(localized: "None"))")
    case .noCategory?: String(localized: "By the rules: \(String(localized: "None"))")
    case .undecided?: String(localized: "By the rules, once its files are known")
    case nil: String(localized: "Chosen by the rules")
    }
  }
}

extension AddOptions {
  /// The category it goes into, as far as can be told now.
  func chosenCategory(given suggestion: CategoryDecision?) -> String? {
    switch category {
    case .automatic:
      if case .category(let id)? = suggestion { return id }
      return nil
    case .noCategory: return nil
    case .category(let id): return id
    }
  }
}

extension CategoryStore {
  /// What the rules choose for links that are being added: nil for several, which could each go elsewhere.
  func suggestion(forLinks links: [String]) -> CategoryDecision? {
    let parsed = links.compactMap { try? MagnetLink($0) }
    guard parsed.count == 1, links.count == 1, let link = parsed.first else { return nil }
    return suggestion(forLink: link)
  }
}

/// A row's title with what's chosen in its menu. It can be hit in all of its height.
struct MenuRowLabel: View {
  let title: LocalizedStringKey
  let value: String

  var body: some View {
    ViewThatFits(in: .horizontal) {
      HStack {
        Text(title).foregroundStyle(Color.primary)
        Spacer(minLength: 12)
        Text(value).lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
        Image(systemName: "chevron.up.chevron.down").imageScale(.small).foregroundStyle(.secondary)
      }
      VStack(alignment: .leading, spacing: 2) {
        Text(title).foregroundStyle(Color.primary)
        HStack(spacing: 4) {
          Text(value).foregroundStyle(.secondary)
          Image(systemName: "chevron.up.chevron.down").imageScale(.small).foregroundStyle(.secondary)
        }
      }
      .frame(maxWidth: .infinity, alignment: .leading)
    }
    .contentShape(.rect)
  }
}

/// A folder on this device, or none, from the Files app's picker. Swirl keeps access to it after a restart.
struct FolderChoiceRow: View {
  let title: LocalizedStringKey
  /// What none is called, such as "Usual Place".
  let none: String
  @Binding var path: String?
  @State private var isPicking = false
  /// Set while the folder is a paired server's (ServerFolders.swift).
  @Environment(\.serverFolders) private var serverFolders

  var body: some View {
    Menu {
      Button(none, systemImage: path == nil ? "checkmark" : "tray") { path = nil }
      Button(serverFolders == nil ? "Choose Folder…" : "Type a Folder…", systemImage: "folder.badge.questionmark") { isPicking = true }
    } label: {
      MenuRowLabel(title: title, value: path.map { FilesApp.name(of: URL(filePath: $0, directoryHint: .isDirectory)) } ?? none)
    }
    .fileImporter(isPresented: Binding(get: { isPicking && serverFolders == nil }, set: { isPicking = $0 }), allowedContentTypes: [.folder]) { result in
      guard case .success(let url) = result else { return }
      FolderAccess.remember(url)
      path = url.path
    }
    .serverFolderPrompt(isPresented: Binding(get: { isPicking && serverFolders != nil }, set: { isPicking = $0 }), folders: serverFolders, start: path) {
      path = $0
    }
  }
}

/// Where a category puts finished files: the usual place, a folder on this device, or a folder in the cloud.
struct CategoryPlaceRow: View {
  @Environment(CloudStore.self) private var cloud
  @Binding var place: CategoryPlace?
  @State private var isPicking = false
  @State private var browsing: CloudAccount?
  /// Set while the place is a paired server's (ServerFolders.swift).
  @Environment(\.serverFolders) private var serverFolders

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      Menu {
        if let serverFolders {
          // The server's own folders, which this device can't browse.
          Section(String(localized: "On “\(serverFolders.name)”")) {
            Button("Usual Place", systemImage: place == nil ? "checkmark" : "tray") { place = nil }
            Button("Type a Folder…", systemImage: "folder.badge.questionmark") { isPicking = true }
          }
        } else {
          Section(String(localized: "On this \(UIDevice.current.model)")) {
            Button("Usual Place", systemImage: place == nil ? "checkmark" : "tray") { place = nil }
            Button("Choose Folder…", systemImage: "folder.badge.questionmark") { isPicking = true }
          }
        }
        if !cloud.places.isEmpty {
          Section("In the Cloud") {
            ForEach(cloud.places) { account in
              Button { browsing = account } label: { Label { Text("\(account.name)…") } icon: { account.provider.logo } }
            }
          }
        }
      } label: {
        MenuRowLabel(title: "Finished Files", value: CategoryWords.place(place, cloud: cloud))
      }
      if case .cloud(let text)? = place, CloudLocation(text: text).flatMap({ cloud.account($0.account) }) == nil {
        NoticeLabel(text: String(localized: "This cloud connection was removed. Choose another place."))
      }
    }
    .fileImporter(isPresented: Binding(get: { isPicking && serverFolders == nil }, set: { isPicking = $0 }), allowedContentTypes: [.folder]) { result in
      guard case .success(let url) = result else { return }
      FolderAccess.remember(url)
      place = .folder(url.path)
    }
    .serverFolderPrompt(
      isPresented: Binding(get: { isPicking && serverFolders != nil }, set: { isPicking = $0 }), folders: serverFolders, start: place?.folder
    ) { place = .folder($0) }
    .sheet(item: $browsing) { account in
      let start = place?.cloud.flatMap(CloudLocation.init(text:)).flatMap { $0.account == account.id ? $0.path : nil } ?? ""
      CloudFolderPicker(account: account, start: start) { place = .cloud(CloudLocation(account: account.id, path: $0).text) }
    }
  }
}

/// A folder in the cloud, or none, such as for a copy of what's finished.
struct CloudChoiceRow: View {
  @Environment(CloudStore.self) private var cloud
  let title: LocalizedStringKey
  let none: String
  @Binding var text: String?
  @State private var browsing: CloudAccount?

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      Menu {
        Button(none, systemImage: text == nil ? "checkmark" : "xmark") { text = nil }
        Section("In the Cloud") {
          ForEach(cloud.places) { account in
            Button { browsing = account } label: { Label { Text("\(account.name)…") } icon: { account.provider.logo } }
          }
        }
      } label: {
        MenuRowLabel(title: title, value: text.flatMap(CloudLocation.init(text:)).map { cloud.title(of: $0) } ?? none)
      }
      if let text, CloudLocation(text: text).flatMap({ cloud.account($0.account) }) == nil {
        NoticeLabel(text: String(localized: "This cloud connection was removed. Choose another place."))
      }
    }
    .sheet(item: $browsing) { account in
      let start = text.flatMap(CloudLocation.init(text:)).flatMap { $0.account == account.id ? $0.path : nil } ?? ""
      CloudFolderPicker(account: account, start: start) { text = CloudLocation(account: account.id, path: $0).text }
    }
  }
}

/// Which files are left out when a transfer is added: samples, endings and words in names.
struct SkipRulesFields: View {
  @Binding var rules: FileSkipRules
  @State private var endings = ""
  @State private var words = ""
  @State private var hasLoaded = false

  var body: some View {
    Toggle("Leave out samples", isOn: $rules.skipsSamples)
    LabeledContent("Endings") {
      TextField("Endings", text: $endings, prompt: Text(verbatim: "nfo, txt, exe"))
        .multilineTextAlignment(.trailing)
        .textInputAutocapitalization(.never)
        .autocorrectionDisabled()
        .onChange(of: endings) { if hasLoaded { rules.endings = Self.endings(in: endings) } }
    }
    LabeledContent("Words in Names") {
      TextField("Words in Names", text: $words, prompt: Text("trailer, extras"))
        .multilineTextAlignment(.trailing)
        .textInputAutocapitalization(.never)
        .autocorrectionDisabled()
        .onChange(of: words) { if hasLoaded { rules.words = Self.words(in: words) } }
        .onAppear {
          guard !hasLoaded else { return }
          endings = rules.endings.joined(separator: ", ")
          words = rules.words.joined(separator: ", ")
          hasLoaded = true
        }
    }
  }

  /// "nfo, .txt exe" is ["nfo", "txt", "exe"], and never more than the engine keeps.
  static func endings(in text: String) -> [String] {
    let parts = text.split { $0 == "," || $0 == ";" || $0.isWhitespace }.map { String($0).trimmingCharacters(in: CharacterSet(charactersIn: ". ")) }
    return Array(parts.filter { !$0.isEmpty }.prefix(100))
  }

  /// Words can have spaces, so only commas part them.
  static func words(in text: String) -> [String] {
    Array(text.split { $0 == "," || $0 == ";" }.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.prefix(100))
  }
}
