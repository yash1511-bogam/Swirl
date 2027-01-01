import SwiftUI
import TorrentEngine
import UniformTypeIdentifiers

/// The options every new transfer has.
struct AddOptions {
  var location: SaveLocation = .folder(FolderAccess.defaultDownloadsFolder)
  var startsNow = true
  var isSequential = false
  var priority: TransferPriority = .normal
  var labels: Set<String> = []
  /// More cloud folders that get the files too.
  var copies: [CloudLocation] = []
  /// Its files may be in the cloud folder already.
  var usesFilesThere = false
  /// `.automatic` lets the categories' rules choose.
  var category: CategoryChoice = .automatic
  /// The person chose the place, so a category's own doesn't replace it.
  var placeIsChosen = false

  @MainActor init(_ settings: AppSettings? = nil) {
    guard let settings else { return }
    location = settings.downloadLocation
    startsNow = settings.startAutomatically
  }

  func engineOptions(at location: SaveLocation) -> AddTorrentOptions {
    var options = AddTorrentOptions()
    options.save(to: location)
    options.alsoSendTo = copies.map(\.text)
    options.startPaused = !startsNow
    options.sequential = isSequential
    options.priority = priority
    options.labels = labels.sorted()
    options.usesFilesThere = usesFilesThere && location.cloud != nil
    options.category = category
    options.placeIsChosen = placeIsChosen
    return options
  }
}

private struct AddOptionsSection: View {
  @Environment(TorrentStore.self) private var store
  @Binding var options: AddOptions
  /// A private torrent gives nothing back from the cloud while seeding from there is off. A link doesn't say yet.
  var isPrivate = false
  /// What the categories' rules choose for it, or nil for several links that could each go elsewhere.
  var suggestion: CategoryDecision?
  @State private var isNaming = false
  @State private var newLabel = ""

  var body: some View {
    Section {
      CategoryChoiceRow(options: $options, suggestion: suggestion)
      DestinationRow(location: Binding(get: { options.location }, set: { options.location = $0; options.placeIsChosen = true }))
      AlsoSendToRow(copies: $options.copies, location: options.location)
      if options.location.cloud != nil { CloudAddOptions(usesFilesThere: $options.usesFilesThere, isPrivate: isPrivate) }
      Picker("Priority", selection: $options.priority) {
        ForEach(TransferPriority.ordered) { Label($0.title, systemImage: $0.symbol).tag($0) }
      }
      Toggle("Start transfer immediately", isOn: $options.startsNow)
      Toggle("Download sequentially", isOn: $options.isSequential)
      VStack(alignment: .leading, spacing: 8) {
        Text("Labels").padding(.top, 4)
        FlowLayout(spacing: 8) {
          ForEach(names, id: \.self) { name in
            ChoiceChip(title: name, symbol: "tag", isOn: options.labels.contains(name), isOnCard: true) {
              withAnimation(Motion.considerate(Motion.light)) { options.labels.formSymmetricDifference([name]) }
            }
          }
          ChoiceChip(title: String(localized: "New Label…"), symbol: "plus", isOn: false, isOnCard: true) { isNaming = true }
        }
      }
    }
    .listRowBackground(Color.cardFill)
    .alert("New Label", isPresented: $isNaming) {
      TextField("Label Name", text: $newLabel, prompt: Text("Linux ISOs"))
      Button("Add") {
        let name = newLabel.trimmingCharacters(in: .whitespaces)
        if !name.isEmpty { options.labels.insert(name) }
        newLabel = ""
      }
      Button("Cancel", role: .cancel) {}
    }
  }

  private var names: [String] { Set(store.labels.map(\.name)).union(options.labels).sorted { $0.localizedStandardCompare($1) == .orderedAscending } }
}

/// Finishes adding: asks for the folder first if the person wants to be asked every time.
private struct AsksForFolder: ViewModifier {
  @Environment(AppSettings.self) private var settings
  @Binding var isAsking: Bool
  let picked: (SaveLocation) -> Void

  func body(content: Content) -> some View {
    content.fileImporter(isPresented: $isAsking, allowedContentTypes: [.folder]) { result in
      guard case .success(let url) = result else { return }
      FolderAccess.remember(url)
      picked(.folder(url))
    }
  }
}

extension AppSettings {
  /// Whether to ask where this one goes: only if nothing else was picked for it.
  func asks(for location: SaveLocation) -> Bool { asksWhereToSave && downloadCloud == nil && location == downloadLocation }
}

struct AddTorrentSheet: View {
  @Environment(TorrentStore.self) private var store
  @Environment(AppSettings.self) private var settings
  @Environment(\.dismiss) private var dismiss
  let pending: PendingTorrent
  @State private var options = AddOptions()
  @State private var skipped: Set<Int> = []
  @State private var priorities: [Int: FilePriority] = [:]
  /// The files its category leaves out, while the person hasn't chosen others.
  @State private var autoSkipped: Set<Int> = []
  @State private var isAsking = false
  @State private var closed: Set<String> = []
  /// What its pieces need on this device on their way to the cloud, if they're too large for memory.
  @State private var space: TemporarySpace?

  private var info: TorrentInfo { pending.metainfo.info }
  private var selectedSize: Int64 { info.contentFiles.filter { !skipped.contains($0.index) }.reduce(0) { $0 + $1.length } }

  var body: some View {
    NavigationStack {
      Form {
        Section {
          HStack(spacing: 12) {
            Image(systemName: info.isMultiFile ? "folder.fill" : "document.fill")
              .font(.system(size: 30))
              .foregroundStyle(.tint)
              .frame(width: 56, height: 56)
              .background(Color.accentColor.opacity(0.12), in: .rect(cornerRadius: 16, style: .continuous))
              .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
              Text(info.name).font(.headline).lineLimit(6)
              Text(summary).font(.subheadline).foregroundStyle(.secondary)
              if let comment = pending.metainfo.comment, !comment.isEmpty { Text(comment).font(.footnote).foregroundStyle(.secondary).lineLimit(3) }
            }
          }
          .padding(.vertical, 4)
        }
        .listRowBackground(Color.cardFill)
        AddOptionsSection(options: $options, isPrivate: info.isPrivate, suggestion: suggestion)
        // Or on a paired server instead: Remote/ServerScreens.swift.
        Section { AddOnServerPicker(pending: pending.id) }
        if let space { TemporarySpaceSection(space: space) }
        if info.contentFiles.count > 1 { files }
      }
      .canvasForm()
      .navigationTitle("Add Torrent")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) { Button("Cancel", systemImage: "xmark") { dismiss() } }
      }
      .barsOnTop()
      .safeAreaInset(edge: .bottom) {
        BigButton(title: "Add", detail: String(localized: "\(Format.bytes(selectedSize)) will be downloaded."), symbol: "arrow.down") {
          if settings.asks(for: options.location) { isAsking = true } else { add(options.location) }
        }
        .disabled(selectedSize == 0 && !info.contentFiles.allSatisfy { $0.length == 0 } || space?.isEnough == false)
      }
    }
    .modifier(AsksForFolder(isAsking: $isAsking, picked: add))
    .whenOpened { options = AddOptions(settings) }
    .onChange(of: options.location, initial: true) { measureSpace() }
    .onChange(of: skipped) { measureSpace() }
    // The category's files to leave out are unchecked, unless the person chose files themselves.
    .onChange(of: options.chosenCategory(given: suggestion), initial: true) { _, category in
      guard skipped == autoSkipped else { return }
      let wanted = store.categories.skippedFiles(of: info, category: category)
      skipped = wanted
      autoSkipped = wanted
    }
  }

  /// What the categories' rules choose for it.
  private var suggestion: CategoryDecision { store.categories.suggestion(for: pending.metainfo) }

  private func measureSpace() {
    space = options.location.cloud == nil ? nil : store.session.temporarySpace(for: info, files: Set(info.contentFiles.map(\.index)).subtracting(skipped))
  }

  private var files: some View {
    let all = info.contentFiles.map {
      FileSnapshot(index: $0.index, path: $0.path, length: $0.length, progress: 0, priority: skipped.contains($0.index) ? .skip : priorities[$0.index] ?? .normal)
    }
    return Section {
      ForEach(rows(FileNode.tree(from: all), 0), id: \.node.id) { row in
        let node = row.node, isWanted = node.indices.contains { !skipped.contains($0) }
        HStack(spacing: 8) {
          Button {
            Haptics.play(.tick)
            withAnimation(Motion.considerate(Motion.light)) {
              if isWanted { skipped.formUnion(node.indices) } else { skipped.subtract(node.indices) }
            }
          } label: {
            HStack(spacing: 8) {
              Image(systemName: isWanted ? "checkmark.circle.fill" : "circle")
                .font(.system(size: 22, weight: .medium))
                .foregroundStyle(isWanted ? AnyShapeStyle(.tint) : AnyShapeStyle(.tertiary))
                .contentTransition(.symbolEffect(.replace))
              Image(systemName: node.children != nil ? "folder.fill" : node.file?.symbol ?? "document").foregroundStyle(.secondary).frame(width: 24)
              VStack(alignment: .leading, spacing: 2) {
                Text(node.name).lineLimit(2).truncationMode(.middle)
                Text(caption(node)).font(.caption).monospacedDigit().foregroundStyle(.secondary)
              }
              Spacer(minLength: 0)
            }
            .contentShape(.rect)
          }
          .buttonStyle(.plain)
          .accessibilityAddTraits(isWanted ? .isSelected : [])
          if node.children != nil {
            Button { Motion.run { closed.formSymmetricDifference([node.id]) } } label: {
              Label("Show Files", systemImage: "chevron.right")
                .rotationEffect(.degrees(closed.contains(node.id) ? 0 : 90))
                .fingerSized(width: 34, height: Metrics.touch)
            }
            .labelStyle(.iconOnly)
            .font(.footnote.weight(.bold))
            .foregroundStyle(.tertiary)
            .buttonStyle(.borderless)
          }
        }
        .padding(.leading, CGFloat(row.depth) * 20)
        .contextMenu {
          ForEach(FilePriority.downloadable, id: \.self) { priority in
            Button(priority.title, systemImage: priority.symbol) {
              for index in node.indices { priorities[index] = priority }
              skipped.subtract(node.indices)
            }
          }
          Divider()
          Button("Don’t Download", systemImage: "nosign") { skipped.formUnion(node.indices) }
        }
      }
    } header: {
      HStack {
        Text("Files")
        Spacer()
        Button("Select All") { skipped.removeAll() }
        Text(verbatim: "·")
        Button("Select None") { skipped = Set(info.contentFiles.map(\.index)) }
      }
      .textCase(nil)
      .font(.subheadline)
    } footer: {
      Text("Hold a file to choose its priority.")
    }
    .listRowBackground(Color.cardFill)
  }

  private func rows(_ nodes: [FileNode], _ depth: Int) -> [(node: FileNode, depth: Int)] {
    nodes.flatMap { [($0, depth)] + (closed.contains($0.id) ? [] : rows($0.children ?? [], depth + 1)) }
  }

  private func caption(_ node: FileNode) -> String {
    let set = Set(node.indices.compactMap { priorities[$0] })
    return ([Format.bytes(node.length)] + (set.count == 1 ? set.filter { $0 != .normal }.map(\.title) : [])).joined(separator: " · ")
  }

  private var summary: String {
    var parts = [Format.bytes(info.totalSize), String(localized: "\(info.contentFiles.count) files")]
    parts.append(info.version == .hybrid ? String(localized: "Hybrid") : info.version.rawValue.uppercased())
    if info.isPrivate { parts.append(String(localized: "Private")) }
    return parts.joined(separator: " · ")
  }

  private func add(_ location: SaveLocation) {
    var new = options.engineOptions(at: location)
    new.filePriorities = priorities.filter { $0.value != .normal }
    for index in skipped { new.filePriorities[index] = .skip }
    store.add(data: pending.data, options: new)
    Haptics.play(.success)
    dismiss()
  }
}

struct AddMagnetSheet: View {
  @Environment(TorrentStore.self) private var store
  @Environment(AppSettings.self) private var settings
  @Environment(\.dismiss) private var dismiss
  @State private var text = ""
  @State private var options = AddOptions()
  @State private var isAsking = false
  @FocusState private var isTyping: Bool

  private var links: [String] {
    text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
  }
  private var isValid: Bool { !links.isEmpty && links.allSatisfy { (try? MagnetLink($0)) != nil } }

  var body: some View {
    NavigationStack {
      Form {
        Section {
          TextField("Magnet Links", text: $text, prompt: Text("magnet:?xt=urn:btih:…"), axis: .vertical)
            .lineLimit(3...7)
            .font(.callout.monospaced())
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .keyboardType(.URL)
            .focused($isTyping)
          if text.isEmpty {
            PasteButton(payloadType: String.self) { pasted in text = pasted.joined(separator: "\n") }
              .buttonBorderShape(.capsule)
          } else {
            ForEach(links.compactMap { (try? MagnetLink($0))?.displayName }, id: \.self) { Label($0, systemImage: "link").lineLimit(2) }
          }
        } footer: {
          if WebLinksNotice.applies(to: text) {
            WebLinksNotice(text: text) { dismiss() }
          } else if !text.isEmpty, !isValid {
            NoticeLabel(text: String(localized: "One of these isn’t a valid magnet link."))
          } else {
            Text("Paste one link per line.")
          }
        }
        .listRowBackground(Color.cardFill)
        AddOptionsSection(options: $options, suggestion: store.categories.suggestion(forLinks: links))
        Section { AddOnServerPicker() }
      }
      .canvasForm()
      .navigationTitle("Add Magnet Link")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel", systemImage: "xmark") { dismiss() } } }
      .barsOnTop()
      .safeAreaInset(edge: .bottom) {
        BigButton(title: "Add", symbol: "arrow.down") {
          if settings.asks(for: options.location) { isAsking = true } else { add(options.location) }
        }
        .disabled(!isValid)
      }
    }
    .modifier(AsksForFolder(isAsking: $isAsking, picked: add))
    .whenOpened {
      options = AddOptions(settings)
      text = store.magnetDraft
      store.magnetDraft = ""
      isTyping = text.isEmpty
    }
  }

  private func add(_ location: SaveLocation) {
    store.addMagnet(text, options: options.engineOptions(at: location))
    Haptics.play(.success)
    dismiss()
  }
}

/// The one thing a sheet is for, wide and at the bottom where the thumb is.
struct BigButton: View {
  let title: LocalizedStringKey
  var detail: String?
  var symbol: String?
  let action: () -> Void
  @Environment(\.isEnabled) private var isEnabled

  var body: some View {
    Button(action: action) {
      VStack(spacing: 2) {
        HStack(spacing: 8) {
          if let symbol { Image(systemName: symbol) }
          Text(title)
        }
        .font(.headline)
        if let detail { Text(detail).font(.caption).opacity(0.85) }
      }
      .foregroundStyle(isEnabled ? AnyShapeStyle(.white) : AnyShapeStyle(.secondary))
      .frame(maxWidth: .infinity, minHeight: 56)
      .contentShape(.capsule)
    }
    .buttonStyle(.plain)
    .glassEffect(isEnabled ? .regular.tint(.accentColor).interactive() : .regular, in: .capsule)
    .dynamicTypeSize(...DynamicTypeSize.accessibility1)
    .frame(maxWidth: Metrics.readable)
    .padding(.horizontal, Metrics.margin)
    .padding(.top, 8)
    .padding(.bottom, 8)
    .frame(maxWidth: .infinity)
    .background { BarBackdrop() }
  }
}

struct CreateTorrentSheet: View {
  @Environment(TorrentStore.self) private var store
  @Environment(\.dismiss) private var dismiss
  @State private var source: URL?
  @State private var format: TorrentCreator.Format = .hybrid
  @State private var pieceLength = 0
  @State private var trackers = ""
  /// Web servers with the same files (BEP 19), one per line.
  @State private var webSeeds = ""
  @State private var comment = ""
  @State private var isPrivate = false
  @State private var startsSeeding = true
  @State private var progress: Double?
  @State private var task: Task<Void, Never>?
  @State private var isPickingFile = false
  @State private var isPickingFolder = false
  @State private var made: URL?

  private let pieceSizes = [0, 16, 32, 64, 128, 256, 512, 1024, 2048, 4096, 8192, 16384]

  var body: some View {
    NavigationStack {
      Form {
        Section {
          if let source {
            Label { Text(source.lastPathComponent).lineLimit(2) } icon: { Image(systemName: source.hasDirectoryPath ? "folder.fill" : "document.fill").foregroundStyle(.tint) }
          }
          Button(source == nil ? "Choose a File…" : "Choose Another File…", systemImage: "document") { isPickingFile = true }
          Button(source == nil ? "Choose a Folder…" : "Choose Another Folder…", systemImage: "folder") { isPickingFolder = true }
            .fileImporter(isPresented: $isPickingFolder, allowedContentTypes: [.folder], onCompletion: take)
        } header: {
          Text("Content")
        }
        .listRowBackground(Color.cardFill)

        Section {
          Picker("Format", selection: $format) {
            Text("Hybrid (v1 + v2)").tag(TorrentCreator.Format.hybrid)
            Text("BitTorrent v1").tag(TorrentCreator.Format.v1)
            Text("BitTorrent v2").tag(TorrentCreator.Format.v2)
          }
          Picker("Piece Size", selection: $pieceLength) {
            ForEach(pieceSizes, id: \.self) { Text($0 == 0 ? String(localized: "Automatic") : Format.bytes(Int64($0 * 1024))).tag($0) }
          }
        } footer: {
          Text("Hybrid torrents work with every client and add BitTorrent v2’s stronger per-file verification.")
        }
        .listRowBackground(Color.cardFill)

        Section {
          TextField("Trackers", text: $trackers, prompt: Text("udp://tracker.example.org:1337/announce"), axis: .vertical)
            .lineLimit(3...6)
            .font(.callout.monospaced())
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .keyboardType(.URL)
        } header: {
          Text("Trackers")
        } footer: {
          Text("One URL per line. Leave a blank line between tiers.")
        }
        .listRowBackground(Color.cardFill)

        Section {
          TextField("Web Seeds", text: $webSeeds, prompt: Text(verbatim: "https://example.org/files/"), axis: .vertical)
            .lineLimit(2...4)
            .font(.callout.monospaced())
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .keyboardType(.URL)
        } header: {
          Text("Web Seeds")
        } footer: {
          Text("Web servers that have the same files, one per line. For several files, the address of the folder that holds the torrent’s folder.")
        }
        .listRowBackground(Color.cardFill)

        Section {
          TextField("Comment", text: $comment)
          Toggle("Private torrent", isOn: $isPrivate)
          Toggle("Start seeding after creating", isOn: $startsSeeding)
        } footer: {
          Text("Private torrents only use trackers, not DHT, peer exchange or local discovery.")
        }
        .listRowBackground(Color.cardFill)
      }
      .canvasForm()
      .navigationTitle("Create Torrent")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button("Cancel", systemImage: "xmark") {
            task?.cancel()
            dismiss()
          }
        }
      }
      .barsOnTop()
      .fileImporter(isPresented: $isPickingFile, allowedContentTypes: [.item], onCompletion: take)
      .safeAreaInset(edge: .bottom) {
        if let progress {
          ProgressView("Hashing content…", value: progress).padding(16).card(radius: 24).padding(.horizontal, Metrics.margin).padding(.bottom, 8)
        } else if let made {
          BigButton(title: "Share Torrent File…", symbol: "square.and.arrow.up") { ShareSheet.present([made]) }
        } else {
          BigButton(title: "Create…", symbol: "wand.and.sparkles", action: create).disabled(source == nil)
        }
      }
      .interactiveDismissDisabled(progress != nil)
    }
  }

  private func take(_ result: Result<URL, any Error>) {
    guard case .success(let url) = result else { return }
    FolderAccess.remember(url)
    source = url
    made = nil
  }

  private func create() {
    guard let source else { return }
    var options = TorrentCreator.Options()
    options.format = format
    options.pieceLength = pieceLength == 0 ? nil : pieceLength * 1024
    options.comment = comment.isEmpty ? nil : comment
    options.isPrivate = isPrivate
    options.webSeeds = webSeeds.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    options.trackerTiers = trackers.components(separatedBy: "\n\n").map {
      $0.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }.filter { !$0.isEmpty }
    let seeds = startsSeeding, final = options
    progress = 0
    task = Task {
      let reporter = ProgressRelay { progress = $0 }
      do {
        let data = try await Task.detached(priority: .userInitiated) {
          try TorrentCreator().create(from: source, options: final) { reporter.send($0) }
        }.value
        let file = MediaFileSaver.available(source.lastPathComponent + ".torrent", in: .documentsDirectory)
        try data.write(to: file, options: .atomic)
        if seeds {
          var add = AddTorrentOptions()
          add.saveDirectory = source.deletingLastPathComponent()
          store.add(data: data, options: add)
        }
        Haptics.play(.success)
        Motion.run {
          progress = nil
          made = file
        }
      } catch {
        progress = nil
        store.presentedError = PresentedError(title: String(localized: "Couldn’t Create the Torrent"), message: error.localizedDescription)
      }
    }
  }
}
