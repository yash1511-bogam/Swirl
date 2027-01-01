import Foundation

/// Blocklists and lasting bans for the session: they start before anything connects, follow the settings while
/// transfers go on, and are what the apps' Privacy pages and lists of peers use. The work itself is `AddressFilter`'s, in
/// `SessionNetwork`, which the factory's policy asks first.
extension TorrentSession {
  /// Where the lists and their tables are kept: next to the library, in a folder of their own.
  static func blocklistFolder(next databaseURL: URL) -> URL {
    databaseURL.deletingLastPathComponent().appending(path: "Blocklists", directoryHint: .isDirectory)
  }

  /// The bans from the library, the lists' tables, and the loop that loads lists when they're due.
  func startBlocklists() async {
    let network = self.network
    await network.addressFilter.start(
      AddressFilter.Environment(
        database: database, router: { network.router.withLock { $0 } }, network: { network.factory.monitor.current },
        statusChanged: { [weak self] in Task { await self?.wake() } }))
  }

  func stopBlocklists() async { await network.addressFilter.stop() }

  func blocklistSettingsChanged(from old: BlocklistSettings, to new: BlocklistSettings) {
    guard old != new else { return }
    network.addressFilter.apply(new)
  }

  // MARK: For the apps

  /// The same as `statistics.blocklist`, at once.
  public nonisolated var blocklistStatus: BlocklistStatus { network.addressFilter.status }

  /// Loads lists from the web now, those named or every one that's on, also on mobile data: the person asked for it.
  public func updateBlocklists(_ ids: [UUID]? = nil) async {
    await network.addressFilter.update(ids, byHand: true)
    wake()
  }

  /// Takes a file as the list `id`, which the app then puts in the settings as an imported `BlocklistSource` with that ID.
  /// Throws a `BlocklistProblem` if it can't be read, and then nothing changed.
  public func importBlocklist(_ id: UUID, from file: URL) async throws -> BlocklistStatus.List {
    defer { wake() }
    return try await network.addressFilter.importList(id, from: file)
  }

  /// The bans that hold now, the latest first.
  public nonisolated func bans() -> [AddressBan] { network.addressFilter.activeBans() }

  /// Bans an address for every transfer, until `ends`, or until it's lifted if that's nil. What's open to it closes at once.
  /// False if it's no address in numbers.
  @discardableResult
  public func ban(_ address: String, until ends: Date? = nil, context: String? = nil) -> Bool {
    defer { wake() }
    return network.addressFilter.ban(address, until: ends, context: context)
  }

  public func liftBan(_ address: String) {
    network.addressFilter.lift(address)
    wake()
  }

  public func liftAllBans() {
    network.addressFilter.liftAll()
    wake()
  }
}
