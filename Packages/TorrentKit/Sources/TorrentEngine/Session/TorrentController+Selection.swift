import Foundation

/// Links to part of a torrent (BEP 53). A link that's copied from a transfer with files left out names the files that are
/// wanted (`so=`), so that whoever opens it gets the same part. Files count as the torrent lists them, padding included, as
/// in libtorrent; a link of the whole torrent names none.
extension TorrentController {
  /// Notes which files a link names now. Called whenever what's wanted changes (`recomputeWanted`).
  func noteLinkSelection() {
    guard let info, filePriorities.count == info.files.count else {
      parts.linkSelection = nil
      return
    }
    var wanted = Set<Int>(), isPart = false
    for file in info.files where !file.isPadding {
      if filePriorities[file.index] == .skip { isPart = true } else { wanted.insert(file.index) }
    }
    parts.linkSelection = isPart && !wanted.isEmpty ? wanted : nil
  }

  /// What a link to this transfer names of its files: before the metadata is there, what the link it came from named.
  var linkSelection: Set<Int>? { info == nil ? selectedFiles : parts.linkSelection }

  /// A link to a torrent that's here already: the files it names that were left out are wanted again, at normal priority,
  /// as BEP 53 says. A link to the whole torrent changes nothing.
  func selectMore(_ files: Set<Int>) {
    guard let info else {
      // A selection only narrows what's wanted, and without one everything is.
      if let selected = selectedFiles { selectedFiles = selected.union(files) }
      return
    }
    var changes: [Int: FilePriority] = [:]
    for index in files where info.files.indices.contains(index) && !info.files[index].isPadding && filePriorities[index] == .skip {
      changes[index] = .normal
    }
    guard !changes.isEmpty else { return }
    setFilePriorities(changes)
  }
}
