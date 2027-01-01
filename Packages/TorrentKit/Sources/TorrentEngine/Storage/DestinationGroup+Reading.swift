import Foundation

/// A group of places is read from the first one that can be read and has the file. The file says which one that was.
extension DestinationGroup: ReadableTorrentDestination {
  /// The first readable place's account. Reading from another one of the group counts for it too.
  var readingAccount: String {
    members.lazy.compactMap { ($0.destination as? any ReadableTorrentDestination)?.readingAccount }.first ?? ""
  }

  func look(at path: [String], place: String?) async throws -> DestinationFile? {
    let places = Self.places(in: place, count: members.count)
    var failure: (any Error)?
    var isReadable = false
    for (index, member) in members.enumerated() {
      guard let readable = member.destination as? any ReadableTorrentDestination else { continue }
      isReadable = true
      do {
        if var file = try await readable.look(at: path, place: places[index]) {
          file.member = index
          return file
        }
      } catch {
        // The next one may have it. Only if none does, this is what's said.
        failure = failure ?? error
      }
    }
    if let failure { throw failure }
    // None of them can be read, which says nothing about whether the file is there.
    guard isReadable else { throw UnreadablePlace() }
    return nil
  }

  func read(_ file: DestinationFile, range: Range<Int64>) async throws -> DestinationBytes {
    guard let index = file.member, members.indices.contains(index), let readable = members[index].destination as? any ReadableTorrentDestination
    else { throw UnreadablePlace() }
    var inner = file
    inner.member = nil
    return try await readable.read(inner, range: range)
  }
}

/// A place that only takes files was asked for one.
struct UnreadablePlace: Error {}
