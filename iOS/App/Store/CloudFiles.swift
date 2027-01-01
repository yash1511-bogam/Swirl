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
  /// In an encrypted connection, how many items the service has here that its passwords don't decrypt, which aren't shown.
  private(set) var hidden = 0
  var problem: String?
  @ObservationIgnored private var loading: Task<Void, Never>?
  /// Folders that were already seen show at once while they're looked at again.
  @ObservationIgnored private var seen: [String: [CloudItem]] = [:]

  func show(_ path: String, on drive: (any CloudDrive)?) {
    loading?.cancel()
    self.path = path
    items = seen[path] ?? []
    problem = nil
    hidden = 0
    guard let drive else {
      problem = CloudError.connectionRemoved.localizedDescription
      return
    }
    hidden = (drive as? CryptDrive)?.hiddenCount(in: path) ?? 0
    isLoading = true
    loading = Task {
      do {
        let found = try await drive.list(path).sorted {
          $0.isFolder != $1.isFolder ? $0.isFolder : $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
        guard !Task.isCancelled else { return }
        seen[path] = found
        items = found
        hidden = (drive as? CryptDrive)?.hiddenCount(in: path) ?? 0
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
    return MediaKinds.symbol(of: name)
  }

  /// Video and sound, including kinds only other apps can play.
  var isPlayable: Bool {
    guard !isFolder, (size ?? 0) > 0 else { return false }
    return MediaKinds.isPlayable(name)
  }
}

