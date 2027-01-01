import QuickLook
import SwiftUI
import TorrentEngine

struct FilesPart: View {
  @Environment(AppModel.self) private var app
  @Environment(TorrentStore.self) private var store
  let torrent: TorrentSnapshot
  let files: [FileSnapshot]

  @State private var closed: Set<String> = []
  @State private var renaming: FileSnapshot?
  @State private var newName = ""
  @State private var preview: URL?

  private struct Row: Identifiable {
    var node: FileNode
    var depth: Int
    var id: String { node.id }
  }

  var body: some View {
    VStack(spacing: 8) {
      if files.isEmpty || !torrent.hasMetadata {
        ContentUnavailableView(
          torrent.hasMetadata ? "No Files" : "Waiting for Metadata", systemImage: "folder",
          description: Text(torrent.hasMetadata ? "" : "Files appear once peers share the torrent’s details.")
        )
        .centredInFreeSpace()
      } else {
        HStack {
          Text("\(files.count { $0.priority != .skip }) of \(files.count) files").foregroundStyle(.secondary)
          Spacer()
          Menu("Choose") {
            Button("Download All", systemImage: "checkmark.circle") { set(files.map(\.index), .normal) }
            Button("Skip All", systemImage: "nosign") { set(files.map(\.index), .skip) }
          }
          .disabled(!store.canControlShown)
        }
        .partHeader()
        let priorities = Dictionary(uniqueKeysWithValues: files.map { ($0.index, $0.priority) })
        LazyVStack(spacing: 0) {
          let rows = visible(FileNode.tree(from: files), 0)
          ForEach(rows) { row in
            fileRow(row, priorities)
            if row.id != rows.last?.id { Divider().padding(.leading, 60 + CGFloat(row.depth) * 20) }
          }
        }
        .card(radius: 20)
        .clipShape(.rect(cornerRadius: 20))
      }
    }
    .quickLookPreview($preview)
    .alert("Rename File", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
      TextField("Name", text: $newName)
      Button("Rename") { rename() }
      Button("Cancel", role: .cancel) { renaming = nil }
    }
  }

  private func visible(_ nodes: [FileNode], _ depth: Int) -> [Row] {
    nodes.flatMap { node in
      [Row(node: node, depth: depth)] + (closed.contains(node.id) ? [] : visible(node.children ?? [], depth + 1))
    }
  }

  private func fileRow(_ row: Row, _ priorities: [Int: FilePriority]) -> some View {
    let node = row.node, states = Set(node.indices.compactMap { priorities[$0] })
    let isWanted = states.contains { $0 != .skip }, isMixed = states.count > 1 && states.contains(.skip)
    return HStack(spacing: 8) {
      Button {
        Haptics.play(.tick)
        set(node.indices, isWanted ? .skip : .normal)
      } label: {
        Image(systemName: isWanted ? (isMixed ? "minus.circle.fill" : "checkmark.circle.fill") : "circle")
          .font(.system(size: 22, weight: .medium))
          .foregroundStyle(isWanted ? AnyShapeStyle(.tint) : AnyShapeStyle(.tertiary))
          .contentTransition(.symbolEffect(.replace))
          .frame(width: Metrics.touch, height: Metrics.touch)
      }
      .buttonStyle(.pressSmall)
      .disabled(!store.canControlShown)
      .accessibilityLabel(isWanted ? "Download \(node.name)" : "Skip \(node.name)")
      Button { tap(node) } label: {
        HStack(spacing: 12) {
          Image(systemName: node.children != nil ? "folder.fill" : node.file?.symbol ?? "document")
            .font(.system(size: 19))
            .foregroundStyle(node.children != nil ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
            .frame(width: 26)
          VStack(alignment: .leading, spacing: 2) {
            Text(node.name).lineLimit(2).truncationMode(.middle).foregroundStyle(isWanted ? .primary : .secondary)
            Text(caption(node, isWanted, states)).font(.caption).monospacedDigit().foregroundStyle(.secondary)
          }
          .multilineTextAlignment(.leading)
          Spacer(minLength: 0)
          if node.children != nil {
            Image(systemName: "chevron.right")
              .font(.footnote.weight(.bold))
              .foregroundStyle(.tertiary)
              .rotationEffect(.degrees(closed.contains(node.id) ? 0 : 90))
          } else if isWanted, node.progress >= 1 {
            Image(systemName: "checkmark.circle.fill").foregroundStyle(.green).accessibilityLabel("Complete")
          } else if node.file?.isPlayable == true, isWanted {
            Image(systemName: "play.circle.fill").font(.title3).foregroundStyle(.tint).accessibilityLabel("Play")
          }
        }
        .contentShape(.rect)
      }
      .buttonStyle(.press)
    }
    .padding(.leading, 6 + CGFloat(row.depth) * 20)
    .padding(.trailing, 16)
    .padding(.vertical, 8)
    .background(alignment: .bottomLeading) {
      // Each file fills up along its own bottom edge.
      if isWanted, node.progress < 1, node.progress > 0 {
        Rectangle().fill(Color.accentColor.opacity(0.55)).frame(height: 2)
          .scaleEffect(x: node.progress, anchor: .leading)
          .animation(Motion.isReduced ? nil : .smooth(duration: 0.7), value: node.progress)
      }
    }
    .background(Color.cardFill)
    .contextMenu { menu(node) }
  }

  private func caption(_ node: FileNode, _ isWanted: Bool, _ states: Set<FilePriority>) -> String {
    var parts = [Format.bytes(node.length)]
    if isWanted, node.progress < 1 { parts.append(Format.percent(node.progress)) }
    if states.count == 1, let priority = states.first, priority != .normal { parts.append(priority.title) }
    if let check = node.file?.check { parts.append(check.title) }
    return parts.joined(separator: " · ")
  }

  @ViewBuilder private func menu(_ node: FileNode) -> some View {
    // A server's files are on the server, and one that this device may only look at isn't changed from here.
    let isHere = store.remote == nil, canControl = store.canControlShown
    if let file = node.file {
      // Also while it's on its way to the cloud, and from there once it arrived.
      if file.isPlayable, canControl { Button("Play", systemImage: "play.rectangle") { app.play(file, of: torrent.id) } }
      if file.progress >= 1, torrent.destination == nil, isHere {
        Button("Preview", systemImage: "eye") { show(file) }
        Button("Share…", systemImage: "square.and.arrow.up") { withURL(of: file) { ShareSheet.present([$0]) } }
      }
    }
    if canControl {
      Menu("Priority", systemImage: "chevron.up.2") {
        ForEach(FilePriority.downloadable, id: \.self) { priority in
          Button(priority.title, systemImage: priority.symbol) { set(node.indices, priority) }
        }
        Divider()
        Button("Don’t Download", systemImage: "nosign") { set(node.indices, .skip) }
      }
    }
    if let file = node.file {
      if canControl {
        Button("Rename…", systemImage: "pencil") {
          newName = file.name
          renaming = file
        }
      }
      if isHere {
        Button(
          torrent.destination == nil ? "Show in Files" : "Show in Cloud Storage",
          systemImage: torrent.destination == nil ? "folder" : "externaldrive.badge.icloud"
        ) {
          if torrent.destination != nil { store.revealInFinder([torrent.id]) } else { withURL(of: file) { FilesApp.show($0) } }
        }
      }
    }
  }

  private func tap(_ node: FileNode) {
    if node.children != nil {
      Motion.run { closed.formSymmetricDifference([node.id]) }
    } else if let file = node.file, torrent.destination == nil {
      // A server's file plays through the connection; there's nothing of it here to preview.
      if file.isPlayable, file.priority != .skip, store.canControlShown {
        app.play(file, of: torrent.id)
      } else if file.progress >= 1, store.remote == nil {
        show(file)
      }
    }
  }

  private func show(_ file: FileSnapshot) { withURL(of: file) { preview = $0 } }

  private func withURL(of file: FileSnapshot, _ action: @escaping @MainActor (URL) -> Void) {
    // A server's files are on the server: there's nothing to open here.
    guard store.remote == nil else { return Haptics.play(.failure) }
    Task { if let url = await store.fileURL(for: torrent.id, file: file.index) { action(url) } }
  }

  private func set(_ indices: [Int], _ priority: FilePriority) {
    store.setFilePriorities(torrent.id, Dictionary(uniqueKeysWithValues: indices.map { ($0, priority) }))
  }

  private func rename() {
    guard let file = renaming else { return }
    let name = newName, id = torrent.id
    renaming = nil
    Task {
      do { try await store.renameFile(id, index: file.index, to: name) } catch {
        store.presentedError = PresentedError(title: String(localized: "Couldn’t Rename the File"), message: error.localizedDescription)
      }
    }
  }
}
