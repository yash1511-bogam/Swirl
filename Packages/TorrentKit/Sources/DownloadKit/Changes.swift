import Foundation

// Changes to downloads that are in the list already: another place for the file, a new home for a finished file, and
// downloads that come back from a backup.
extension DownloadEngine {
  /// Another address of the same file, for a download that's in the list already. It's asked like the others once it's
  /// needed, and never gets a sign-in: one written into the address is dropped.
  public func addMirror(_ url: URL, to id: DownloadID) async throws {
    guard let download = downloads[id] else { throw DownloadError.notFound }
    let address = DownloadSignIn.split(url).url
    let scheme = address.scheme?.lowercased() ?? ""
    guard scheme == "http" || scheme == "https" || configuration.sources[scheme] != nil else {
      throw scheme.isEmpty ? DownloadError.notWebAddress : DownloadError.unsupported(scheme: scheme)
    }
    guard !(address.host() ?? "").isEmpty, address.absoluteString.utf8.count <= 8_192 else { throw DownloadError.notWebAddress }
    try await download.addMirror(DownloadMirror(address))
  }

  /// A finished file was moved by the app, such as from the folder for unfinished downloads to its category's place. It's
  /// shown and opened there from now on.
  public func relocate(_ id: DownloadID, to file: URL) async {
    await downloads[id]?.relocate(to: file)
  }

  /// Adds a download the way a backup had it: an unfinished one waits paused, and a finished one is in the list with its
  /// file, if the file is still there. One that's in the list already stays as it is.
  @discardableResult
  public func adopt(_ request: DownloadRequest, finished file: URL?, on date: Date?, size: Int64?, check: DownloadCheck) async throws -> DownloadStatus? {
    if let existing = status(of: request.id) { return existing }
    try await add(request, start: false)
    guard let download = downloads[request.id] else { return nil }
    if let file { await download.adopt(file: file, finished: date ?? Date(), size: size, check: check) }
    return await download.status
  }
}

extension FileDownload {
  func addMirror(_ mirror: DownloadMirror) async throws {
    guard !request.mirrors.contains(where: { $0.url == mirror.url }), !saved.foundMirrors.contains(where: { $0.url == mirror.url }) else { return }
    guard request.mirrors.count < DownloadLimits.mirrors else { throw DownloadError.tooMuch }
    saved.request.mirrors.append(mirror)
    // A run that's under way asks it from now on, where bytes from several places may be joined. Otherwise the next run does.
    if runner != nil, isSetUp, sources.count < DownloadLimits.mirrors, !sources.contains(where: { $0.mirror.url == mirror.url }) {
      let url = mirror.url
      let scheme = url.scheme?.lowercased() ?? ""
      let isWeb = scheme == "http" || scheme == "https"
      let other = isWeb ? nil : context.sources[scheme]
      if isWeb || other != nil {
        let host = AddressRules.host(of: url) ?? ""
        let standard = min(request.connections ?? context.connectionsPerServer, other?.connectionsPerServer ?? .max)
        let stats = SourceStats(priority: mirror.priority, limit: max(1, context.servers.limit(for: host, standard: max(standard, 1))))
        sources.append(Source(mirror: mirror, url: url, host: host, stats: stats, other: other, isOriginal: false))
      }
    }
    await saveNow()
    publish(force: true)
  }

  func relocate(to file: URL) async {
    guard saved.state == .done, case .folder = request.destination else { return }
    saved.file = file
    saved.name = file.lastPathComponent
    saved.request.destination = .folder(file.deletingLastPathComponent())
    await saveNow()
    publish(force: true)
  }

  func adopt(file: URL, finished: Date, size: Int64?, check: DownloadCheck) async {
    guard runner == nil, case .folder = request.destination else { return }
    saved.state = .done
    saved.file = file
    saved.name = file.lastPathComponent
    saved.size = size
    saved.finished = finished
    saved.check = check
    saved.error = nil
    saved.request.destination = .folder(file.deletingLastPathComponent())
    await saveNow()
    publish(force: true)
  }
}

extension DownloadEngine {
  /// What a download asks for, as it was added and changed since, such as for a backup.
  public func request(of id: DownloadID) async -> DownloadRequest? { await downloads[id]?.saved.request }
}
