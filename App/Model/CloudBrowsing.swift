import CloudStorage
import Foundation
import Observation

/// Renaming, moving, copying, links, searching inside folders and the free space, as the browsers of the Mac and the iPhone
/// offer them. Only what the connection's service can do is offered (`CloudDrive.capabilities`).
@Observable
@MainActor
final class CloudManagement {
  enum Sheet: Identifiable {
    case move([CloudItem])
    case copy([CloudItem])
    case share(CloudItem)
    case sync

    var id: String {
      switch self {
      case .move(let items): "move " + items.map(\.path).joined(separator: "\n")
      case .copy(let items): "copy " + items.map(\.path).joined(separator: "\n")
      case .share(let item): "share " + item.path
      case .sync: "sync"
      }
    }
  }

  var sheet: Sheet?
  /// What's getting another name. A short question rather than a page on the iPhone.
  var renaming: CloudItem?
  var problem: (title: String, message: String)?
  /// Said once something worked that isn't seen at once, such as copies that go through this device.
  var notice: String?
  private(set) var isWorking = false
  private(set) var space: CloudSpace?

  /// Searching every folder inside the one that's shown, with the service's own search.
  var searchesInside = false
  private(set) var results: [CloudItem] = []
  private(set) var isSearching = false
  private(set) var searchProblem: String?
  @ObservationIgnored private var searching: Task<Void, Never>?
  @ObservationIgnored private var searched: String?

  func search(_ text: String, in folder: String, on drive: (any CloudDrive)?) {
    let query = CloudSearch.query(text) ?? ""
    let key = folder + "\n" + query
    guard searchesInside, key != searched else { return }
    searched = key
    searching?.cancel()
    results = []
    searchProblem = nil
    isSearching = false
    guard !query.isEmpty, let drive else { return }
    isSearching = true
    searching = Task {
      // Typing goes on for a moment. Each letter would be a request.
      try? await Task.sleep(for: .milliseconds(400))
      guard !Task.isCancelled else { return }
      let result = await Task.detached { try await drive.search(query, in: folder) }.result
      guard !Task.isCancelled else { return }
      isSearching = false
      switch result {
      case .success(let found):
        results = found.sorted { $0.isFolder != $1.isFolder ? $0.isFolder : $0.path.localizedStandardCompare($1.path) == .orderedAscending }
      case .failure(let error): searchProblem = error.localizedDescription
      }
    }
  }

  func stopSearching() {
    searching?.cancel()
    searched = nil
    results = []
    isSearching = false
  }

  func loadSpace(on drive: (any CloudDrive)?) {
    guard let drive, drive.capabilities.contains(.space) else { return }
    Task {
      // Some servers only say once connected that they can't. Then there's simply nothing to show.
      space = try? await Task.detached { try await drive.space() }.value
    }
  }

  // MARK: Doing it

  func rename(_ item: CloudItem, to name: String, on drive: (any CloudDrive)?, done: @escaping () -> Void) {
    let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
    perform(String(localized: "Couldn’t Rename It"), done: done) {
      guard let drive else { throw CloudError.connectionRemoved }
      _ = try await Task.detached { try await drive.rename(item, to: name) }.value
    }
  }

  func move(_ items: [CloudItem], to folder: String, on drive: (any CloudDrive)?, done: @escaping () -> Void) {
    perform(String(localized: "Couldn’t Move Everything"), done: done) {
      guard let drive else { throw CloudError.connectionRemoved }
      for item in items { _ = try await Task.detached { try await drive.move(item, to: folder) }.value }
    }
  }

  /// At the service where it can, and otherwise through this device, or the server whose connection it is, as uploads.
  func copy(_ items: [CloudItem], from account: UUID, to place: CloudLocation, uploads: CloudUploads, cloud: CloudStore, done: @escaping () -> Void) {
    perform(String(localized: "Couldn’t Copy Everything"), done: done) {
      let outcome = try await uploads.copy(items, from: account, to: place, cloud: cloud)
      if outcome.queued > 0 {
        self.notice =
          cloud.server != nil
          ? String(localized: "Files copied through the server: \(outcome.queued). They’re in the list of uploads of “\(cloud.title(of: place))”.")
          : String(localized: "Files copied through this device: \(outcome.queued). They’re in the list of uploads of “\(cloud.title(of: place))”.")
      }
    }
  }

  func shareLink(for item: CloudItem, lasting lifetime: CloudLinkLifetime?, on drive: (any CloudDrive)?) async throws -> URL {
    guard let drive else { throw CloudError.connectionRemoved }
    return try await Task.detached {
      if let lifetime { try await drive.shareLink(for: item, lasting: lifetime) } else { try await drive.shareLink(for: item) }
    }.value
  }

  private func perform(_ title: String, done: @escaping () -> Void, _ work: @escaping @MainActor () async throws -> Void) {
    isWorking = true
    Task {
      do { try await work() } catch is CancellationError {} catch { problem = (title, error.localizedDescription) }
      isWorking = false
      done()
    }
  }
}
