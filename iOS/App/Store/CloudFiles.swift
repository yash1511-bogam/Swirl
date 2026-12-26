import CloudStorage
import Foundation
import Observation
import UniformTypeIdentifiers

// The Mac has the same two stores beside its cloud browser, in a file that needs AppKit.

/// One cloud folder, as the browser and the folder picker show it.
@Observable
@MainActor
final class CloudFolder {
  private(set) var path = ""
  private(set) var items: [CloudItem] = []
  private(set) var isLoading = false
  var problem: String?
  @ObservationIgnored private var loading: Task<Void, Never>?
  /// Folders that were already seen show at once while they're looked at again.
  @ObservationIgnored private var seen: [String: [CloudItem]] = [:]

  func show(_ path: String, on drive: (any CloudDrive)?) {
    loading?.cancel()
    self.path = path
    items = seen[path] ?? []
    problem = nil
    guard let drive else {
      problem = CloudError.connectionRemoved.localizedDescription
      return
    }
    isLoading = true
    loading = Task {
      do {
        let found = try await drive.list(path).sorted {
          $0.isFolder != $1.isFolder ? $0.isFolder : $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
        guard !Task.isCancelled else { return }
        seen[path] = found
        items = found
      } catch {
        guard !Task.isCancelled else { return }
        problem = error.localizedDescription
      }
      isLoading = false
    }
  }

  func reload(on drive: (any CloudDrive)?) { show(path, on: drive) }
}

extension CloudItem {
  var symbol: String {
    if isFolder { return "folder.fill" }
    guard let type = UTType(filenameExtension: (name as NSString).pathExtension) else { return "document" }
    return type.symbol
  }

  /// Video and sound, including kinds only other apps can play.
  var isPlayable: Bool {
    guard !isFolder, (size ?? 0) > 0 else { return false }
    let ext = (name as NSString).pathExtension.lowercased()
    return UTType(filenameExtension: ext)?.conforms(to: .audiovisualContent) == true || ["mkv", "webm", "flv", "ogg", "opus", "avi", "ts", "m2ts"].contains(ext)
  }
}

/// Files from this device on their way to the cloud.
@Observable
@MainActor
final class CloudUploads {
  struct Item: Identifiable {
    let id = UUID()
    var file: URL
    var location: CloudLocation
    var size: Int64
    var sent: Int64 = 0
    var problem: String?
    var isDone = false
    var name: String { CloudPath.name(location.path) }
  }

  private(set) var items: [Item] = []
  /// Goes up with every finished file, so the browser knows to look again.
  private(set) var finished = 0
  @ObservationIgnored private var task: Task<Void, Never>?
  @ObservationIgnored private var current: (id: UUID, task: Task<Void, any Error>)?
  @ObservationIgnored private var drives: [UUID: any CloudDrive] = [:]

  func items(in account: UUID) -> [Item] { items.filter { $0.location.account == account } }

  /// Adds files, and folders with everything in them.
  func add(_ urls: [URL], to folder: CloudLocation, on drive: (any CloudDrive)?) {
    guard let drive else { return }
    drives[folder.account] = drive
    for url in urls {
      // Kept open until the app quits: an upload can take a while and be tried again.
      _ = url.startAccessingSecurityScopedResource()
      var files: [(URL, String)] = []
      if url.hasDirectoryPath {
        let all = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles])
        while let file = all?.nextObject() as? URL {
          guard (try? file.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true else { continue }
          files.append((file, url.lastPathComponent + file.path.dropFirst(url.path.count)))
        }
      } else {
        files = [(url, url.lastPathComponent)]
      }
      items += files.map { file, name in
        Item(
          file: file, location: CloudLocation(account: folder.account, path: CloudPath.join(folder.path, name)),
          size: Int64((try? file.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0))
      }
    }
    start()
  }

  func retry(_ id: UUID) {
    guard let index = items.firstIndex(where: { $0.id == id }) else { return }
    items[index].problem = nil
    items[index].sent = 0
    start()
  }

  func remove(_ id: UUID) {
    if current?.id == id { current?.task.cancel() }
    items.removeAll { $0.id == id }
  }

  func removeAll(in account: UUID) { for item in items(in: account) { remove(item.id) } }

  private func start() {
    guard task == nil else { return }
    task = Task {
      while let item = items.first(where: { !$0.isDone && $0.problem == nil }) { await upload(item) }
      task = nil
    }
  }

  private func upload(_ item: Item) async {
    guard let drive = drives[item.location.account] else { return remove(item.id) }
    let relay = ProgressRelay { [weak self] fraction in self?.update(item.id) { $0.sent = Int64(fraction * Double($0.size)) } }
    let work = Task.detached {
      let parent = CloudPath.parent(item.location.path)
      let taken: [String]
      do { taken = try await drive.list(parent).map(\.name) } catch CloudError.notFound { taken = [] }
      let path = CloudPath.join(parent, CloudPath.available(item.name, among: taken))
      try await drive.upload(item.file, to: path) { relay.send(item.size > 0 ? Double($0) / Double(item.size) : 1) }
    }
    current = (item.id, work)
    do {
      try await work.value
      items.removeAll { $0.id == item.id }
      finished += 1
    } catch {
      update(item.id) { $0.problem = error.localizedDescription }
    }
    current = nil
  }

  private func update(_ id: UUID, _ change: (inout Item) -> Void) {
    if let index = items.firstIndex(where: { $0.id == id }) { change(&items[index]) }
  }
}
