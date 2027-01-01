import SwiftUI
import TorrentEngine
import UniformTypeIdentifiers

struct AddTorrentSheet: View {
  @Environment(TorrentStore.self) private var store
  @Environment(AppSettings.self) private var settings
  @Environment(\.dismiss) private var dismiss
  let pending: PendingTorrent

  @State private var skipped: Set<Int> = []
  @State private var priorities: [Int: FilePriority] = [:]
  @State private var location: SaveLocation = .folder(FolderAccess.defaultDownloadsFolder)
  /// More cloud folders that get the files too.
  @State private var copies: [CloudLocation] = []
  @State private var startNow = true
  @State private var sequential = false
  @State private var priority: TransferPriority = .normal
  @State private var labels: Set<String> = []
  /// What its pieces need on this Mac on their way to the cloud, if they're too large for memory.
  @State private var space: TemporarySpace?
  /// Its files may be in the cloud folder already.
  @State private var usesFilesThere = false
  /// The rules' choice of category unless the person picks another, and whether they chose the place.
  @State private var category: CategoryChoice = .automatic
  @State private var placeIsChosen = false

  private var info: TorrentInfo { pending.metainfo.info }
  private var suggestion: CategoryDecision { store.categories.suggestion(for: pending.metainfo) }
  private var locks: AddCategoryPicker.Locks { AddCategoryPicker.locks(category, suggestion, store.categories) }
  private var selectedSize: Int64 {
    info.contentFiles.filter { !skipped.contains($0.index) }.reduce(0) { $0 + $1.length }
  }

  var body: some View {
    let files = info.contentFiles.map {
      FileSnapshot(index: $0.index, path: $0.path, length: $0.length, progress: 0, priority: skipped.contains($0.index) ? .skip : priorities[$0.index] ?? .normal)
    }
    NavigationStack {
      Form {
        Section {
          HStack(spacing: 12) {
            Image(systemName: info.isMultiFile ? "folder.fill" : "document.fill")
              .font(.largeTitle)
              .foregroundStyle(Color.accentColor)
              .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
              Text(info.name)
                .font(.headline)
                .lineLimit(2)
              Text(summary)
                .font(.subheadline)
                .foregroundStyle(.secondary)
            }
          }
          .padding(.vertical, 4)
        }

        if info.contentFiles.count > 1 {
          Section {
            List {
              OutlineGroup(FileNode.tree(from: files), children: \.children) { node in
                Toggle(isOn: Binding(
                  get: { node.indices.contains { !skipped.contains($0) } },
                  set: { wanted in
                    if wanted { skipped.subtract(node.indices) } else { skipped.formUnion(node.indices) }
                  })
                ) {
                  HStack {
                    Text(node.name).lineLimit(1).truncationMode(.middle)
                    Spacer()
                    if let priority = chosenPriority(of: node) { Text(priority.title).foregroundStyle(.secondary) }
                    Text(Format.bytes(node.length)).foregroundStyle(.secondary).monospacedDigit()
                  }
                }
                .toggleStyle(.checkbox)
                .contextMenu { priorityMenu(for: node) }
              }
            }
            .frame(minHeight: 160, maxHeight: 260)
          } header: {
            HStack {
              Text("Files")
              Spacer()
              Button("Select All") { skipped.removeAll() }
              Button("Select None") { skipped = Set(info.contentFiles.map(\.index)) }
            }
            .buttonStyle(.borderless)
          }
        }

        Section {
          AddCategoryPicker(
            choice: $category, suggestion: suggestion, location: $location, placeIsChosen: $placeIsChosen, info: info, skipped: $skipped,
            priority: $priority, startNow: $startNow, sequential: $sequential)
          // Or on a paired server instead: ServerViews.swift.
          AddOnServerPicker(pending: pending.id)
          DestinationPicker(location: $location)
          AlsoSendToPicker(copies: $copies, location: location)
          if let space { TemporarySpaceNote(space: space) }
          if location.cloud != nil { CloudAddOptions(usesFilesThere: $usesFilesThere, isPrivate: info.isPrivate) }
          Picker("Priority", selection: $priority) {
            ForEach(TransferPriority.ordered) { Text($0.title).tag($0) }
          }
          .disabled(locks.priority)
          AddLabelsMenu(labels: $labels)
          Toggle("Start transfer immediately", isOn: $startNow)
            .disabled(locks.start)
          Toggle("Download sequentially", isOn: $sequential)
            .help("Downloads pieces in order, so files can be previewed sooner. Slightly less efficient for the swarm.")
            .disabled(locks.sequential)
        } footer: {
          Text("\(Format.bytes(selectedSize)) will be downloaded.")
            .foregroundStyle(.secondary)
        }
      }
      .formStyle(.grouped)
      .sheetTitle("Add Torrent")
      .toolbar {
        ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
        ToolbarItem(placement: .confirmationAction) {
          Button("Add") { add() }
            .disabled(selectedSize == 0 && !info.contentFiles.allSatisfy { $0.length == 0 } || space?.isEnough == false)
        }
      }
    }
    .frame(width: 520, height: info.contentFiles.count > 1 ? 660 : 450)
    .onAppear {
      location = settings.downloadLocation
      startNow = settings.startAutomatically
    }
    .onChange(of: location, initial: true) { measureSpace() }
    .onChange(of: skipped) { measureSpace() }
  }

  /// The priority its files have, when it's one and the same and not the usual one.
  private func chosenPriority(of node: FileNode) -> FilePriority? {
    let all: Set<FilePriority> = Set(node.indices.map { skipped.contains($0) ? .skip : priorities[$0] ?? .normal })
    guard all.count == 1, let priority = all.first, priority != .normal, priority != .skip else { return nil }
    return priority
  }

  @ViewBuilder private func priorityMenu(for node: FileNode) -> some View {
    Menu("Priority") {
      ForEach(FilePriority.downloadable, id: \.self) { priority in
        Button(priority.title) {
          for index in node.indices { priorities[index] = priority }
          skipped.subtract(node.indices)
        }
      }
      Divider()
      Button("Don’t Download") { skipped.formUnion(node.indices) }
    }
  }

  private func measureSpace() {
    space = location.cloud == nil ? nil : store.session.temporarySpace(for: info, files: Set(info.contentFiles.map(\.index)).subtracting(skipped))
  }

  private var summary: String {
    var parts = [Format.bytes(info.totalSize)]
    parts.append(String(localized: "\(info.contentFiles.count) files"))
    parts.append(info.version == .hybrid ? String(localized: "Hybrid") : info.version.rawValue.uppercased())
    if info.isPrivate { parts.append(String(localized: "Private")) }
    return parts.joined(separator: " · ")
  }

  private func add() {
    // A category that decides the place asks nobody.
    guard let location = placeIsChosen || !locks.place ? settings.locationForDownload(picked: location, named: info.name) : location else { return }
    var options = AddTorrentOptions()
    options.save(to: location)
    options.category = category
    options.placeIsChosen = placeIsChosen
    options.alsoSendTo = copies.map(\.text)
    options.startPaused = !startNow
    options.sequential = sequential
    options.priority = priority
    options.labels = labels.sorted()
    options.usesFilesThere = usesFilesThere && location.cloud != nil
    options.filePriorities = priorities.filter { $0.value != .normal }
    for index in skipped { options.filePriorities[index] = .skip }
    store.add(data: pending.data, options: options)
    dismiss()
  }
}

struct AddMagnetSheet: View {
  @Environment(TorrentStore.self) private var store
  @Environment(AppSettings.self) private var settings
  @Environment(\.dismiss) private var dismiss
  @State private var text = ""
  @State private var location: SaveLocation = .folder(FolderAccess.defaultDownloadsFolder)
  /// More cloud folders that get the files too.
  @State private var copies: [CloudLocation] = []
  @State private var startNow = true
  @State private var sequential = false
  @State private var priority: TransferPriority = .normal
  @State private var labels: Set<String> = []
  /// Its files may be in the cloud folder already.
  @State private var usesFilesThere = false
  /// The rules' choice of category unless the person picks another, and whether they chose the place.
  @State private var category: CategoryChoice = .automatic
  @State private var placeIsChosen = false

  private var links: [String] {
    text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
  }
  private var suggestion: CategoryDecision {
    guard links.count == 1, let link = try? MagnetLink(links[0]) else { return .undecided }
    return store.categories.suggestion(forLink: link)
  }
  private var locks: AddCategoryPicker.Locks { AddCategoryPicker.locks(category, suggestion, store.categories) }
  private var isValid: Bool { !links.isEmpty && links.allSatisfy { (try? MagnetLink($0)) != nil } }

  var body: some View {
    NavigationStack {
      Form {
        Section {
          TextField("Magnet Links", text: $text, prompt: Text("magnet:?xt=urn:btih:…"), axis: .vertical)
            .lineLimit(3...6)
            .font(.body.monospaced())
            .labelsHidden()
        } footer: {
          if WebLinksNotice.applies(to: text) {
            WebLinksNotice(text: text) { dismiss() }
          } else if !text.isEmpty, !isValid {
            Label("One of these isn’t a valid magnet link.", systemImage: "exclamationmark.triangle")
              .foregroundStyle(.orange)
          } else {
            HStack {
              Text("Paste one link per line.")
                .foregroundStyle(.secondary)
              Spacer()
              // The clipboard is only read when the person asks for it.
              if text.isEmpty {
                PasteLinksButton { result in
                  if case .text(let pasted) = result { text = pasted.trimmingCharacters(in: .whitespacesAndNewlines) }
                }
              }
            }
          }
        }
        Section {
          AddCategoryPicker(
            choice: $category, suggestion: suggestion, isForMany: links.count > 1, location: $location, placeIsChosen: $placeIsChosen,
            skipped: .constant([]), priority: $priority, startNow: $startNow, sequential: $sequential)
          AddOnServerPicker()
          DestinationPicker(location: $location)
          AlsoSendToPicker(copies: $copies, location: location)
          // Whether it's private is only known once its file list arrived.
          if location.cloud != nil { CloudAddOptions(usesFilesThere: $usesFilesThere) }
          Picker("Priority", selection: $priority) {
            ForEach(TransferPriority.ordered) { Text($0.title).tag($0) }
          }
          .disabled(locks.priority)
          AddLabelsMenu(labels: $labels)
          Toggle("Start transfer immediately", isOn: $startNow)
            .disabled(locks.start)
          Toggle("Download sequentially", isOn: $sequential)
            .disabled(locks.sequential)
        }
      }
      .formStyle(.grouped)
      .sheetTitle("Add Magnet Link")
      .toolbar {
        ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
        ToolbarItem(placement: .confirmationAction) {
          Button("Add") {
            let name = links.count == 1 ? (try? MagnetLink(links[0]))?.displayName : nil
            // A category that decides the place asks nobody.
            guard let location = placeIsChosen || !locks.place ? settings.locationForDownload(picked: location, named: name) : location else { return }
            var options = AddTorrentOptions()
            options.save(to: location)
            options.category = category
            options.placeIsChosen = placeIsChosen
            options.alsoSendTo = copies.map(\.text)
            options.startPaused = !startNow
            options.sequential = sequential
            options.priority = priority
            options.labels = labels.sorted()
            options.usesFilesThere = usesFilesThere && location.cloud != nil
            store.addMagnet(text, options: options)
            dismiss()
          }
          .disabled(!isValid)
        }
      }
    }
    .frame(width: 520, height: 450)
    .onAppear {
      location = settings.downloadLocation
      startNow = settings.startAutomatically
      if text.isEmpty {
        text = store.magnetDraft
        store.magnetDraft = ""
      }
    }
  }
}

/// Labels for what's being added: those there are, and new ones.
private struct AddLabelsMenu: View {
  @Environment(TorrentStore.self) private var store
  @Binding var labels: Set<String>
  @State private var isNaming = false
  @State private var newLabel = ""

  private var names: [String] { Self.sorted(Set(store.labels.map(\.name)).union(labels)) }
  private var chosen: String { labels.isEmpty ? String(localized: "None") : Self.sorted(labels).joined(separator: ", ") }

  private static func sorted(_ names: Set<String>) -> [String] { names.sorted { $0.localizedStandardCompare($1) == .orderedAscending } }

  var body: some View {
    LabeledContent("Labels") {
      Menu {
        ForEach(names, id: \.self) { name in
          Toggle(name, isOn: Binding(get: { labels.contains(name) }, set: { if $0 { labels.formUnion([name]) } else { labels.subtract([name]) } }))
        }
        if !names.isEmpty { Divider() }
        Button("New Label…") { isNaming = true }
      } label: {
        // Many labels would make the button wider than the sheet.
        Text(verbatim: chosen.count > 40 ? String(chosen.prefix(39)) + "…" : chosen)
      }
      .fixedSize()
      .help(chosen)
      .accessibilityLabel("Labels")
      .accessibilityValue(chosen)
    }
    .alert("New Label", isPresented: $isNaming) {
      TextField("Label Name", text: $newLabel, prompt: Text("Linux ISOs"))
      Button("Add") {
        let name = newLabel.trimmingCharacters(in: .whitespaces)
        if !name.isEmpty { labels.formUnion([name]) }
        newLabel = ""
      }
      Button("Cancel", role: .cancel) { newLabel = "" }
    }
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
  @State private var startSeeding = true
  @State private var progress: Double?
  @State private var task: Task<Void, Never>?

  private let pieceSizes = [0, 16, 32, 64, 128, 256, 512, 1024, 2048, 4096, 8192, 16384]

  var body: some View {
    NavigationStack {
      Form {
        Section {
          LabeledContent("Content") {
            HStack {
              if let source {
                Image(nsImage: NSWorkspace.shared.icon(forFile: source.path))
                  .resizable()
                  .frame(width: 16, height: 16)
                Text(source.lastPathComponent).lineLimit(1).truncationMode(.middle)
              } else {
                Text("No file or folder chosen").foregroundStyle(.secondary)
              }
              Button("Choose…", action: chooseSource)
            }
          }
          Picker("Format", selection: $format) {
            Text("Hybrid (v1 + v2)").tag(TorrentCreator.Format.hybrid)
            Text("BitTorrent v1").tag(TorrentCreator.Format.v1)
            Text("BitTorrent v2").tag(TorrentCreator.Format.v2)
          }
          Picker("Piece Size", selection: $pieceLength) {
            ForEach(pieceSizes, id: \.self) { size in
              Text(size == 0 ? String(localized: "Automatic") : Format.bytes(Int64(size * 1024))).tag(size)
            }
          }
        } footer: {
          Text("Hybrid torrents work with every client and add BitTorrent v2’s stronger per-file verification.")
            .foregroundStyle(.secondary)
        }

        Section("Trackers") {
          TextField("Trackers", text: $trackers, prompt: Text("udp://tracker.example.org:1337/announce"), axis: .vertical)
            .lineLimit(3...6)
            .font(.body.monospaced())
            .labelsHidden()
          Text("One URL per line. Leave a blank line between tiers.")
            .font(.caption)
            .foregroundStyle(.secondary)
        }

        Section("Web Seeds") {
          TextField("Web Seeds", text: $webSeeds, prompt: Text(verbatim: "https://example.org/files/"), axis: .vertical)
            .lineLimit(2...4)
            .font(.body.monospaced())
            .labelsHidden()
          Text("Web servers that have the same files, one per line. For several files, the address of the folder that holds the torrent’s folder.")
            .font(.caption)
            .foregroundStyle(.secondary)
        }

        Section {
          TextField("Comment", text: $comment)
          Toggle("Private torrent", isOn: $isPrivate)
            .help("Private torrents only use trackers, not DHT, peer exchange or local discovery.")
          Toggle("Start seeding after creating", isOn: $startSeeding)
        }

        if let progress {
          Section {
            ProgressView("Hashing content…", value: progress)
          }
        }
      }
      .formStyle(.grouped)
      .sheetTitle("Create Torrent")
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button("Cancel") {
            task?.cancel()
            dismiss()
          }
        }
        ToolbarItem(placement: .confirmationAction) {
          Button("Create…", action: create)
            .disabled(source == nil || progress != nil)
        }
      }
    }
    .frame(width: 540, height: 600)
  }

  private func chooseSource() {
    let panel = NSOpenPanel()
    panel.canChooseDirectories = true
    panel.canChooseFiles = true
    panel.prompt = String(localized: "Choose")
    panel.message = String(localized: "Choose the file or folder to share.")
    if panel.runModal() == .OK, let url = panel.url {
      FolderAccess.remember(url.hasDirectoryPath ? url : url.deletingLastPathComponent())
      source = url
    }
  }

  private func create() {
    guard let source else { return }
    let save = NSSavePanel()
    save.allowedContentTypes = [.torrent]
    save.nameFieldStringValue = source.lastPathComponent + ".torrent"
    guard save.runModal() == .OK, let destination = save.url else { return }

    var options = TorrentCreator.Options()
    options.format = format
    options.pieceLength = pieceLength == 0 ? nil : pieceLength * 1024
    options.comment = comment.isEmpty ? nil : comment
    options.isPrivate = isPrivate
    options.webSeeds = webSeeds.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    options.trackerTiers = trackers.components(separatedBy: "\n\n").map {
      $0.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }.filter { !$0.isEmpty }
    let seed = startSeeding
    let creatorOptions = options
    progress = 0
    task = Task {
      let reporter = ProgressRelay { value in progress = value }
      do {
        let data = try await Task.detached(priority: .userInitiated) {
          try TorrentCreator().create(from: source, options: creatorOptions) { value in reporter.send(value) }
        }.value
        try data.write(to: destination, options: .atomic)
        if seed {
          var add = AddTorrentOptions()
          add.saveDirectory = source.deletingLastPathComponent()
          store.add(data: data, options: add)
        }
        dismiss()
      } catch {
        progress = nil
        store.presentedError = PresentedError(title: String(localized: "Couldn’t Create the Torrent"), message: error.localizedDescription)
      }
    }
  }
}

/// Forwards progress from a background task to the main actor, throttled to whole percents.
final class ProgressRelay: Sendable {
  private let handler: @MainActor @Sendable (Double) -> Void
  private let last = Locked<Int>(-1)

  init(handler: @escaping @MainActor @Sendable (Double) -> Void) { self.handler = handler }

  func send(_ value: Double) {
    let percent = Int(value * 100)
    let changed = last.withLock { previous -> Bool in
      defer { previous = percent }
      return previous != percent
    }
    guard changed else { return }
    Task { @MainActor in handler(value) }
  }
}

/// A small lock-protected value usable from any thread.
final class Locked<Value: Sendable>: @unchecked Sendable {
  private var value: Value
  private let lock = NSLock()
  init(_ value: Value) { self.value = value }
  func withLock<R>(_ body: (inout Value) -> R) -> R {
    lock.lock()
    defer { lock.unlock() }
    return body(&value)
  }
}
