import CloudStorage
import Foundation
import Observation

/// Uploads in parts that were begun at a service and never finished, by connection: what Swirl's own notes know, and what
/// the services list when they're asked. Their parts stay there, and some services charge for them, until they're removed
/// here or the service drops them by itself.
@Observable
@MainActor
final class UnfinishedUploadList {
  struct Look: Equatable {
    var uploads: [UnfinishedUpload]
    /// Whether the service was asked, and listed all it has.
    var isAsked: Bool
    var isComplete: Bool
  }

  private(set) var looks: [UUID: Look] = [:]
  private(set) var looking: Set<UUID> = []
  /// Those being removed now, by their `id`.
  private(set) var removing: Set<String> = []
  private(set) var problems: [UUID: String] = [:]
  /// The connection whose list is open, where it opens on request.
  var reviewing: UUID?
  /// Opens the connections. Set once by the cloud store.
  @ObservationIgnored var drive: (UUID) -> (any CloudDrive)? = { _ in nil }
  /// The paired server whose connections this copy shows, or nil for this device's own (ServerMirror+Lists.swift). Looking and
  /// removing go there, since only the server can reach its services; which list is open stays this device's.
  @ObservationIgnored weak var server: ServerMirrorLists?

  /// - Parameter notes: Where Swirl's notes of its unfinished uploads are kept, encrypted. Nil for a copy that shows another
  ///   Swirl's, which leaves this device's notes where they are.
  init(notes: URL?) {
    guard let notes else { return }
    UnfinishedUploadNotes.use(notes)
  }

  func uploads(in account: UUID) -> [UnfinishedUpload] { looks[account]?.uploads ?? [] }

  /// What the paired server has, in the copy that shows it. This device's own list never gets it.
  func show(server looks: [UUID: Look], looking: Set<UUID>, removing: Set<String>, problems: [UUID: String]) {
    if looks != self.looks { self.looks = looks }
    if looking != self.looking { self.looking = looking }
    if removing != self.removing { self.removing = removing }
    if problems != self.problems { self.problems = problems }
  }

  /// Whether this connection's service keeps unfinished uploads that Swirl can find.
  func canTidy(_ account: UUID) -> Bool {
    if let server { return server.canTidy(account) }
    return drive(account)?.keepsUnfinishedUploads == true
  }

  /// What Swirl's own notes know, without asking the service. A list that the service gave stays.
  func remember(_ account: UUID) {
    if let server { return server.rememberUnfinished(account) }
    guard looks[account]?.isAsked != true, let drive = drive(account) else { return }
    let known = drive.rememberedUploads
    looks[account] = known.isEmpty ? nil : Look(uploads: known, isAsked: false, isComplete: false)
  }

  /// Opens the list of a connection, and asks its service.
  func review(_ account: UUID) {
    reviewing = account
    look(in: account)
  }

  /// Asks the service what it keeps of unfinished uploads.
  func look(in account: UUID) {
    guard !looking.contains(account) else { return }
    if let server { return server.lookForUnfinished(account) }
    guard let drive = drive(account) else {
      problems[account] = CloudError.connectionRemoved.localizedDescription
      return
    }
    looking.insert(account)
    problems[account] = nil
    Task {
      let result = await Task.detached { try await drive.unfinishedUploads() }.result
      looking.remove(account)
      switch result {
      case .success(let found): looks[account] = Look(uploads: found.uploads, isAsked: true, isComplete: found.isComplete)
      case .failure(let error): if !(error is CancellationError) { problems[account] = error.localizedDescription }
      }
    }
  }

  /// Removes one with what the service kept of it.
  func remove(_ upload: UnfinishedUpload, in account: UUID) { remove([upload], in: account) }

  /// Removes all of those Swirl began. Others may belong to apps that are still sending them.
  func removeSwirls(in account: UUID) { remove(uploads(in: account).filter(\.isSwirls), in: account) }

  private func remove(_ uploads: [UnfinishedUpload], in account: UUID) {
    let chosen = uploads.filter { !removing.contains($0.id) }
    guard !chosen.isEmpty else { return }
    if let server { return server.removeUnfinished(chosen.map(\.id), in: account) }
    guard let drive = drive(account) else {
      problems[account] = CloudError.connectionRemoved.localizedDescription
      return
    }
    removing.formUnion(chosen.map(\.id))
    problems[account] = nil
    Task {
      for upload in chosen {
        let result = await Task.detached { try await drive.remove(upload) }.result
        removing.remove(upload.id)
        switch result {
        case .success: looks[account]?.uploads.removeAll { $0.id == upload.id }
        case .failure(let error): problems[account] = Self.reason(error, upload)
        }
      }
      if looks[account]?.uploads.isEmpty == true, looks[account]?.isComplete == true || looks[account]?.isAsked == false { looks[account] = nil }
    }
  }

  private static func reason(_ error: any Error, _ upload: UnfinishedUpload) -> String {
    if case CloudError.busy = error { return String(localized: "“\(upload.name)” is on its way right now, so it can’t be removed.") }
    return error.localizedDescription
  }
}
