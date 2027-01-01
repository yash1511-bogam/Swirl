import CloudStorage
import SwiftUI
import TorrentEngine

/// Everything about one category, in a sheet: where its transfers go, how fast, how long they're shared, how they're
/// added, which files they leave out, the name they get once finished, and what happens then.
struct CategoryEditor: View {
  @Environment(TorrentStore.self) private var store
  @Environment(AppSettings.self) private var settings
  @Environment(CloudStore.self) private var cloud
  @Environment(\.dismiss) private var dismiss
  @State private var category: TransferCategory
  /// Whether it's saved yet. A new one only comes into the list with Done.
  private let isNew: Bool

  @State private var hasPlace: Bool
  @State private var place: SaveLocation
  @State private var limitsDownload: Bool
  @State private var limitsUpload: Bool
  @State private var downloadKB: Int
  @State private var uploadKB: Int
  @State private var hasGoals: Bool
  @State private var hasRatio: Bool
  @State private var ratio: Double
  @State private var hasTime: Bool
  @State private var hours: Int
  @State private var hasOwnSkip: Bool
  @State private var skip: FileSkipRules
  @State private var renames: Bool
  @State private var pattern: String
  @State private var copiesToCloud: Bool
  @State private var runsShortcut: Bool
  @State private var shortcut: String
  @State private var choosingCloud: CloudAccount?
  @State private var previews: [(name: String, result: String)] = []
  @State private var isRemoving = false

  init(category: TransferCategory, isNew: Bool, downloads: URL) {
    _category = State(initialValue: category)
    self.isNew = isNew
    let location: SaveLocation? =
      switch category.place {
      case .folder(let path)?: .folder(URL(filePath: path, directoryHint: .isDirectory))
      case .cloud(let text)?: CloudLocation(text: text).map(SaveLocation.cloud)
      case nil: nil
      }
    _hasPlace = State(initialValue: location != nil)
    _place = State(initialValue: location ?? .folder(downloads))
    _limitsDownload = State(initialValue: (category.downloadLimit ?? 0) > 0)
    _limitsUpload = State(initialValue: (category.uploadLimit ?? 0) > 0)
    _downloadKB = State(initialValue: max((category.downloadLimit ?? 1_024_000) / 1024, 1))
    _uploadKB = State(initialValue: max((category.uploadLimit ?? 102_400) / 1024, 1))
    _hasGoals = State(initialValue: category.seeding != nil)
    _hasRatio = State(initialValue: category.seeding?.ratio != nil)
    _ratio = State(initialValue: category.seeding?.ratio ?? 2)
    _hasTime = State(initialValue: category.seeding?.minutes != nil)
    _hours = State(initialValue: max((category.seeding?.minutes ?? 24 * 60) / 60, 1))
    _hasOwnSkip = State(initialValue: category.skip != nil)
    _skip = State(initialValue: category.skip ?? FileSkipRules())
    _renames = State(initialValue: !(category.naming ?? "").isEmpty)
    _pattern = State(initialValue: category.naming ?? "{name}")
    _copiesToCloud = State(initialValue: category.afterwards.copyToCloud != nil)
    _runsShortcut = State(initialValue: !(category.afterwards.automation ?? "").isEmpty)
    _shortcut = State(initialValue: category.afterwards.automation ?? "")
  }

  private var trimmedName: String { category.name.trimmingCharacters(in: .whitespacesAndNewlines) }
  private var nameProblem: String? {
    if trimmedName.isEmpty { return String(localized: "A category needs a name.") }
    if let other = store.shownCategories.category(named: trimmedName), other.id != category.id {
      return String(localized: "“\(other.name)” is taken by another category.")
    }
    return nil
  }
  private var isCloudPlace: Bool { hasPlace && place.cloud != nil }

  var body: some View {
    VStack(spacing: 0) {
      Form {
        Section {
          TextField("Name", text: $category.name, prompt: Text("Films"))
          if let nameProblem, !category.name.isEmpty { ProblemLabel(text: nameProblem, isWarning: true) }
          Picker("Colour", selection: $category.colour) {
            ForEach(CategoryColour.allCases, id: \.self) { colour in
              Label { Text(colour.title) } icon: { Image(nsImage: Self.swatch(colour)) }.tag(colour)
            }
          }
        }
        placeSection
        limitsSection
        seedingSection
        addingSection
        skipSection
        namingSection
        afterwardsSection
      }
      .formStyle(.grouped)
      Divider()
      HStack {
        if !isNew {
          Button("Remove Category…", role: .destructive) { isRemoving = true }
        }
        Spacer()
        Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
        Button("Done", action: save)
          .keyboardShortcut(.defaultAction)
          .disabled(nameProblem != nil)
      }
      .padding()
    }
    .frame(minWidth: 520, idealWidth: 560, minHeight: 560, idealHeight: 700)
    .appSheet(item: $choosingCloud) { account in
      let current = category.afterwards.copyToCloud.flatMap(CloudLocation.init(text:))
      CloudFolderPicker(account: account, start: current?.account == account.id ? current?.path ?? "" : "", action: "Copy Here") {
        category.afterwards.copyToCloud = CloudLocation(account: account.id, path: $0).text
        copiesToCloud = true
      }
    }
    .confirmationDialog("Remove “\(category.name)”?", isPresented: $isRemoving) {
      Button("Remove Category", role: .destructive) {
        let id = category.id
        let categories = store.shownCategories
        Task { await categories.remove(id) }
        dismiss()
      }
      Button("Cancel", role: .cancel) {}
    } message: {
      Text("Its transfers and their files stay where they are, without a category. The rules that choose it go too.")
    }
    .task(id: previewKey) { await preview() }
  }

  // MARK: Sections

  private var placeSection: some View {
    Section {
      Toggle("Its own place", isOn: $hasPlace)
      if hasPlace {
        DestinationPicker(title: "Finished files go to", location: $place)
      }
      LabeledContent("Unfinished files") {
        HStack {
          Text(category.unfinishedFolder.map { FileManager.default.displayName(atPath: $0) } ?? String(localized: "With the finished ones"))
            .lineLimit(1)
            .truncationMode(.middle)
            .foregroundStyle(.secondary)
            .help(category.unfinishedFolder ?? "")
          Menu("Choose") {
            Button("With the Finished Ones") { category.unfinishedFolder = nil }
            Button("Choose Folder…", systemImage: "folder") { chooseUnfinished() }
          }
          .fixedSize()
          .accessibilityLabel("Choose a folder for unfinished files")
        }
      }
      .disabled(isCloudPlace)
    } header: {
      Text("Place")
    } footer: {
      Text(
        isCloudPlace
          ? "Files go straight to the cloud, so there’s nothing unfinished on this Mac."
          : "Without a place of its own, its transfers go where you choose when you add them. A place you choose then always wins.")
        .foregroundStyle(.secondary)
    }
  }

  private var limitsSection: some View {
    Section("Speed") {
      Toggle("Limit download speed", isOn: $limitsDownload)
      if limitsDownload { SpeedField(title: "Download", value: $downloadKB) }
      Toggle("Limit upload speed", isOn: $limitsUpload)
      if limitsUpload { SpeedField(title: "Upload", value: $uploadKB) }
    }
  }

  private var seedingSection: some View {
    Section {
      Picker("Seeding goals", selection: $hasGoals) {
        Text("Like All Transfers").tag(false)
        Text("Its Own").tag(true)
      }
      if hasGoals {
        Toggle("Stop at a ratio", isOn: $hasRatio)
        if hasRatio {
          LabeledContent("Ratio") {
            TextField("Ratio", value: Binding(get: { ratio }, set: { ratio = min(max($0, 0.1), 1_000) }), format: .number.precision(.fractionLength(1...2)))
              .labelsHidden()
              .multilineTextAlignment(.trailing)
              .frame(width: 70)
          }
        }
        Toggle("Stop after a time", isOn: $hasTime)
        if hasTime {
          Stepper("Hours: \(hours)", value: $hours, in: 1...(24 * 365))
        }
      }
      Picker("When the goal is reached", selection: $category.whenGoalReached) {
        ForEach(GoalAction.allCases, id: \.self) { Text($0.title).tag($0) }
      }
    } header: {
      Text("Seeding")
    } footer: {
      Group {
        if hasGoals, !hasRatio, !hasTime {
          Text("Its transfers share for as long as they run.")
        } else if category.whenGoalReached == .removeWithFiles {
          Text("Files on this Mac go to the Trash. Files in the cloud stay there.")
        }
      }
      .foregroundStyle(.secondary)
    }
  }

  private var addingSection: some View {
    Section {
      Picker("Priority", selection: Binding(get: { category.priority ?? .normal }, set: { category.priority = $0 == .normal ? nil : $0 })) {
        ForEach(TransferPriority.ordered) { Text($0.title).tag($0) }
      }
      Toggle("Add paused", isOn: Binding(get: { category.startsPaused == true }, set: { category.startsPaused = $0 ? true : nil }))
      Toggle("Download sequentially", isOn: Binding(get: { category.sequential == true }, set: { category.sequential = $0 ? true : nil }))
      QueueLimitRow(title: "Downloading at once", value: $category.queue.maxActiveDownloads, range: 1...50)
      QueueLimitRow(title: "Seeding at once", value: $category.queue.maxActiveSeeds, range: 1...100)
    } header: {
      Text("Adding and Queue")
    } footer: {
      Text("The queue’s own limits still count. These keep a category from taking all of them.").foregroundStyle(.secondary)
    }
  }

  private var skipSection: some View {
    Section {
      Picker("Files to leave out", selection: $hasOwnSkip) {
        Text("Like All Transfers").tag(false)
        Text("Its Own").tag(true)
      }
      if hasOwnSkip { SkipRulesFields(rules: $skip) }
    } header: {
      Text("Leaving Out Files")
    } footer: {
      Text("They’re unchecked when a torrent is added, and you can still choose them. A torrent is never left out entirely.").foregroundStyle(.secondary)
    }
  }

  private var namingSection: some View {
    Section {
      Toggle("Rename when finished", isOn: $renames)
      if renames {
        LabeledContent("Pattern") {
          HStack {
            TextField("Pattern", text: $pattern, prompt: Text(verbatim: "{category}/{year}/{name}"))
              .labelsHidden()
              .font(.body.monospaced())
            Menu("Insert") {
              ForEach(NamePattern.Token.allCases, id: \.self) { token in
                Button(token.title) { pattern += "{\(token.rawValue)}" }
              }
            }
            .fixedSize()
          }
        }
        let unknown = NamePattern(pattern).unknownTokens
        if !unknown.isEmpty {
          ProblemLabel(text: String(localized: "Swirl doesn’t know \(unknown.map { "{\($0)}" }.joined(separator: ", ")), so it stays as it is."), isWarning: true)
        }
        ForEach(previews.indices, id: \.self) { index in
          VStack(alignment: .leading, spacing: 2) {
            Text(previews[index].name).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            Text(previews[index].result).font(.callout.monospaced()).lineLimit(2).truncationMode(.middle).textSelection(.enabled)
          }
          .accessibilityElement(children: .combine)
        }
      }
    } header: {
      Text("Name")
    } footer: {
      if renames {
        Text("Each “/” makes a folder. A file of the same name is never replaced: the new one gets a number.").foregroundStyle(.secondary)
      }
    }
  }

  private var afterwardsSection: some View {
    Section {
      Picker("Unpack archives", selection: unpackChoice) {
        Text("No").tag(0)
        Text("Next to the Archive").tag(1)
        Text("Into a Folder").tag(2)
      }
      if case .folder(let path)? = category.afterwards.unpack {
        LabeledContent("Unpack into") {
          Button(FileManager.default.displayName(atPath: path)) { chooseUnpackFolder() }
            .help(path)
        }
      }
      Toggle("Copy to the cloud", isOn: $copiesToCloud)
        .disabled(cloud.places.isEmpty && !copiesToCloud)
      if copiesToCloud {
        LabeledContent("Copy to") {
          Menu {
            ForEach(cloud.places) { account in
              Button { choosingCloud = account } label: { Label { Text("\(account.name)…") } icon: { account.provider.logo } }
            }
          } label: {
            if let location = category.afterwards.copyToCloud.flatMap(CloudLocation.init(text:)) {
              LocationLabel(location: .cloud(location)).lineLimit(1).truncationMode(.middle)
            } else {
              Text("Choose a Folder")
            }
          }
          .fixedSize(horizontal: false, vertical: true)
          .frame(maxWidth: 260, alignment: .trailing)
        }
        if let location = category.afterwards.copyToCloud.flatMap(CloudLocation.init(text:)), cloud.account(location.account) == nil {
          ProblemLabel(text: String(localized: "This cloud connection was removed. Choose another place."))
        }
      }
      Toggle("Notify me", isOn: $category.afterwards.notifies)
      Toggle("Run a Shortcut", isOn: $runsShortcut)
      if runsShortcut {
        TextField("Shortcut", text: $shortcut, prompt: Text("Name of the Shortcut"))
      }
    } header: {
      Text("When a Transfer Is Finished")
    } footer: {
      VStack(alignment: .leading, spacing: 4) {
        Text("In this order: the name, the place, unpacking, the copy, and then the notification and the Shortcut, which gets the place of the files.")
        Text("Swirl unpacks ZIP, tar, gzip and xz, never RAR or 7z, and never runs a program that a torrent brings along.")
      }
      .foregroundStyle(.secondary)
    }
  }

  // MARK: Choices

  private var unpackChoice: Binding<Int> {
    Binding {
      switch category.afterwards.unpack {
      case nil: 0
      case .besideArchive?: 1
      case .folder?: 2
      }
    } set: { choice in
      switch choice {
      case 1: category.afterwards.unpack = .besideArchive
      case 2: chooseUnpackFolder()
      default: category.afterwards.unpack = nil
      }
    }
  }

  private func chooseUnfinished() {
    if let folders = store.serverFolders {
      let message = String(localized: "Choose where unfinished files of “\(trimmedName)” wait.")
      if let path = ServerFolderPrompt.ask(folders, message: message, start: category.unfinishedFolder) { category.unfinishedFolder = path }
      return
    }
    let start = category.unfinishedFolder.map { URL(filePath: $0, directoryHint: .isDirectory) } ?? settings.downloadFolder
    guard let url = FolderAccess.choose(startingAt: start, message: String(localized: "Choose where unfinished files of “\(trimmedName)” wait.")) else { return }
    category.unfinishedFolder = url.path
  }

  private func chooseUnpackFolder() {
    if let folders = store.serverFolders {
      let message = String(localized: "Choose where archives of “\(trimmedName)” are unpacked.")
      var start: String?
      if case .folder(let path)? = category.afterwards.unpack { start = path }
      if let path = ServerFolderPrompt.ask(folders, message: message, start: start) { category.afterwards.unpack = .folder(path) }
      return
    }
    var start = settings.downloadFolder
    if case .folder(let path)? = category.afterwards.unpack { start = URL(filePath: path, directoryHint: .isDirectory) }
    guard let url = FolderAccess.choose(startingAt: start, message: String(localized: "Choose where archives of “\(trimmedName)” are unpacked.")) else { return }
    category.afterwards.unpack = .folder(url.path)
  }

  private func save() {
    var saved = category
    saved.name = trimmedName
    switch place {
    case .folder(let url): saved.place = hasPlace ? .folder(url.path) : nil
    case .cloud(let location): saved.place = hasPlace ? .cloud(location.text) : nil
    }
    if case .cloud? = saved.place { saved.unfinishedFolder = nil }
    saved.downloadLimit = limitsDownload ? max(downloadKB, 1) * 1024 : nil
    saved.uploadLimit = limitsUpload ? max(uploadKB, 1) * 1024 : nil
    saved.seeding = hasGoals ? SeedingGoals(ratio: hasRatio ? ratio : nil, minutes: hasTime ? hours * 60 : nil) : nil
    saved.skip = hasOwnSkip ? skip : nil
    let trimmedPattern = pattern.trimmingCharacters(in: .whitespacesAndNewlines)
    saved.naming = renames && !trimmedPattern.isEmpty && trimmedPattern != "{name}" ? trimmedPattern : nil
    if !copiesToCloud { saved.afterwards.copyToCloud = nil }
    let name = shortcut.trimmingCharacters(in: .whitespacesAndNewlines)
    saved.afterwards.automation = runsShortcut && !name.isEmpty ? name : nil
    store.shownCategories.save(saved)
    dismiss()
  }

  // MARK: Preview of names

  private var previewKey: String { renames ? "\(pattern)\u{1}\(trimmedName)" : "" }

  /// What the pattern makes of a few of its transfers, or of an example when it has none.
  private func preview() async {
    guard renames else { return previews = [] }
    try? await Task.sleep(for: .milliseconds(250))
    guard !Task.isCancelled else { return }
    // The engine knows the saved name. The one being typed is put in its place first.
    let text = pattern.replacingOccurrences(of: "{category}", with: trimmedName, options: .caseInsensitive)
    let own = store.torrents.filter { $0.category == category.id && $0.hasMetadata }
    let chosen = Array((own.isEmpty ? store.torrents.filter(\.hasMetadata) : own).prefix(3))
    var lines: [(name: String, result: String)] = []
    if !chosen.isEmpty {
      let names = await store.shownCategories.namePreview(text, for: chosen.map(\.id), category: category.id)
      lines = chosen.compactMap { torrent in names[torrent.id].map { (torrent.name, $0) } }
    }
    if lines.isEmpty {
      let example = NamePattern.Values(
        name: String(localized: "Holiday Video") + ".mp4", category: trimmedName, trackerHosts: ["tracker.example.org"], added: Date().addingTimeInterval(-86_400 * 3), isFile: true)
      if let rendered = NamePattern(text).render(example) {
        lines = [(String(localized: "For example"), (rendered.folders + [rendered.name]).joined(separator: "/"))]
      }
    }
    guard !Task.isCancelled else { return }
    previews = lines
  }

  /// A small round swatch for the colour menu, which only shows images.
  nonisolated static func swatch(_ colour: CategoryColour) -> NSImage {
    let size = NSSize(width: 12, height: 12)
    let image = NSImage(size: size, flipped: false) { rect in
      let path = NSBezierPath(ovalIn: rect.insetBy(dx: 0.5, dy: 0.5))
      (colour.color.map { NSColor($0) } ?? NSColor.tertiaryLabelColor).setFill()
      path.fill()
      NSColor.separatorColor.setStroke()
      path.lineWidth = 0.5
      path.stroke()
      return true
    }
    image.accessibilityDescription = colour.title
    return image
  }
}

extension NamePattern.Token {
  var title: String {
    switch self {
    case .name: String(localized: "Name")
    case .category: String(localized: "Category")
    case .tracker: String(localized: "Tracker")
    case .date: String(localized: "Date Finished")
    case .year: String(localized: "Year")
    case .month: String(localized: "Month")
    case .day: String(localized: "Day")
    case .time: String(localized: "Time")
    case .added: String(localized: "Date Added")
    }
  }
}

/// A speed in KB/s.
struct SpeedField: View {
  let title: LocalizedStringKey
  @Binding var value: Int

  var body: some View {
    LabeledContent(title) {
      HStack(spacing: 4) {
        TextField(title, value: Binding(get: { value }, set: { value = min(max($0, 1), 10_000_000) }), format: .number)
          .labelsHidden()
          .multilineTextAlignment(.trailing)
          .frame(width: 90)
        Text("KB/s").foregroundStyle(.secondary)
      }
    }
  }
}

/// A limit of the queue that a category may have of its own, or not.
private struct QueueLimitRow: View {
  let title: LocalizedStringKey
  @Binding var value: Int?
  let range: ClosedRange<Int>

  var body: some View {
    Toggle(title, isOn: Binding(get: { value != nil }, set: { value = $0 ? (value ?? range.lowerBound + 1) : nil }))
    if let current = value {
      Stepper("At most \(current)", value: Binding(get: { current }, set: { value = min(max($0, range.lowerBound), range.upperBound) }), in: range)
    }
  }
}

/// Which files are left out when a torrent is added: samples, endings and words.
struct SkipRulesFields: View {
  @Binding var rules: FileSkipRules

  var body: some View {
    Toggle("Leave out samples", isOn: $rules.skipsSamples)
    ListField(title: "Endings", prompt: Text(verbatim: "nfo, txt, exe"), values: $rules.endings)
    ListField(title: "Words in names", prompt: Text("trailer, extras"), values: $rules.words)
  }
}

/// A list typed with commas between its parts. The text is what's typed, so commas and spaces stay while typing.
struct ListField: View {
  let title: LocalizedStringKey
  let prompt: Text
  @Binding var values: [String]
  @State private var text = ""
  @State private var isLoaded = false

  var body: some View {
    TextField(title, text: $text, prompt: prompt)
      .onAppear {
        guard !isLoaded else { return }
        isLoaded = true
        text = values.joined(separator: ", ")
      }
      .onChange(of: text) {
        let parts = text.split(whereSeparator: { $0 == "," || $0 == ";" || $0.isNewline }).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        let limited = Array(parts.prefix(100))
        if limited != values { values = limited }
      }
  }
}
