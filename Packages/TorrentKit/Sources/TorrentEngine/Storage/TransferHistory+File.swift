import Foundation

extension HistoryEntry {
  /// The history as a file, the same as `TorrentSession.exportHistory(as:)` makes it, for a device that shows a server's history:
  /// it makes the file itself from what the server's `history.get` answered, with the categories' names the server has.
  public static func file(_ entries: [HistoryEntry], as format: HistoryFormat, names: [String: String]) throws -> Data {
    try TransferHistory.export(entries, as: format, names: names)
  }
}
