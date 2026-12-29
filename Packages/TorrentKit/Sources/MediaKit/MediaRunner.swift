import Foundation

/// Runs a command-line tool to completion.
enum Command {
  struct Failure: Error { var status: Int32; var output: String }

  static func run(_ path: String, _ arguments: [String]) async throws {
    let result = try await start(URL(filePath: path), arguments, environment: nil, folder: nil, handle: nil) { _ in }
    guard result.status == 0 else { throw MediaError.other("\((path as NSString).lastPathComponent) failed.") }
  }

  struct Result: Sendable {
    var status: Int32
    var output: Data
    var errors: String
  }

  /// - Parameters:
  ///   - handle: Receives the process once it's running, so that it can be stopped.
  ///   - line: Called with each line of standard output. When it's nil the output is collected instead.
  static func start(
    _ tool: URL, _ arguments: [String], environment: [String: String]?, folder: URL?, handle: ProcessHandle?,
    line: (@Sendable (String) -> Void)?
  ) async throws -> Result {
    let process = Process()
    process.executableURL = tool
    process.arguments = arguments
    if let environment { process.environment = environment }
    if let folder { process.currentDirectoryURL = folder }
    let output = Pipe()
    let errors = Pipe()
    process.standardInput = FileHandle.nullDevice
    process.standardOutput = output
    process.standardError = errors

    let exit = AsyncStream<Int32>.makeStream()
    process.terminationHandler = {
      exit.continuation.yield($0.terminationReason == .exit ? $0.terminationStatus : -1)
      exit.continuation.finish()
    }
    try process.run()
    handle?.attach(process)

    async let errorText = onThread {
      // Only the end matters, and a chatty tool shouldn't use much memory.
      var tail = Data()
      while true {
        let chunk = errors.fileHandleForReading.availableData
        if chunk.isEmpty { break }
        tail.append(chunk)
        if tail.count > 65_536 { tail = tail.suffix(32_768) }
      }
      return String(decoding: tail, as: UTF8.self)
    }
    async let collected = onThread { () -> Data in
      guard let line else { return output.fileHandleForReading.readDataToEndOfFile() }
      var pending = Data()
      while true {
        let chunk = output.fileHandleForReading.availableData
        if chunk.isEmpty { break }
        pending.append(chunk)
        while let end = pending.firstIndex(of: 10) {
          line(String(decoding: pending[pending.startIndex..<end], as: UTF8.self))
          pending = Data(pending[pending.index(after: end)...])
        }
      }
      return Data()
    }
    var status: Int32 = -1
    for await value in exit.stream { status = value }
    return await Result(status: status, output: collected, errors: errorText)
  }

  /// Reading a pipe waits for the tool, so it gets a thread of its own instead of holding up one of
  /// the few that Swift's tasks share.
  private static func onThread<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
    await withCheckedContinuation { continuation in
      Thread { continuation.resume(returning: work()) }.start()
    }
  }
}

/// Stops a running tool, even when it's asked to before the tool has started.
final class ProcessHandle: @unchecked Sendable {
  private let lock = NSLock()
  private var process: Process?
  private var isCancelled = false

  var wasCancelled: Bool { lock.withLock { isCancelled } }

  func attach(_ process: Process) {
    let cancelled = lock.withLock {
      self.process = process
      return isCancelled
    }
    if cancelled { stop(process) }
  }

  func cancel() {
    let process = lock.withLock {
      isCancelled = true
      return self.process
    }
    if let process { stop(process) }
  }

  private func stop(_ process: Process) {
    guard process.isRunning else { return }
    // An interrupt lets yt-dlp stop FFmpeg and keep what it has, so the download can continue later.
    process.interrupt()
    DispatchQueue.global().asyncAfter(deadline: .now() + 3) { if process.isRunning { process.terminate() } }
  }
}

/// Looks up links and downloads them with yt-dlp and FFmpeg.
public actor MediaRunner {
  public let tools: MediaTools
  private let downloads: URL
  private let cache: URL
  private let lookups: URL
  private var running: [String: ProcessHandle] = [:]
  private var chains: [String: ProcessChain] = [:]
  #if os(macOS)
  private var players: [String: Process] = [:]
  #endif

  /// - Parameters:
  ///   - folder: Holds unfinished downloads and other working files.
  ///   - tools: The tools inside the app.
  public init(folder: URL, tools: URL) {
    self.tools = MediaTools(bundled: tools, updates: folder.appending(path: "Updates"))
    downloads = folder.appending(path: "Unfinished")
    cache = folder.appending(path: "Cache")
    lookups = folder.appending(path: "Lookups")
  }

  public var isBusy: Bool { !running.isEmpty || !chains.isEmpty }

  /// What FFmpeg may do on a Mac, where it runs outside the app's sandbox.
  private enum Rights {
    /// Read and write what it's handed, and nothing else.
    case none
    /// Fetch things from the web, as yt-dlp asks it to, and save them in a folder.
    case web(URL?)
    /// Read a file that the app serves.
    case local(URL)
  }

  private func environment(_ rights: Rights) -> [String: String] {
    var values = environment
    #if os(macOS)
    switch rights {
    case .none: break
    case .web(let folder):
      values["SWIRL_ADDRESS"] = "web"
      values["SWIRL_FOLDER"] = folder?.path
    case .local(let url): values["SWIRL_ADDRESS"] = "localhost:\(url.port ?? 80)"
    }
    #endif
    return values
  }

  private var environment: [String: String] {
    var values = ["PATH": "/usr/bin:/bin", "HOME": NSHomeDirectory(), "TMPDIR": NSTemporaryDirectory(), "LANG": "en_US.UTF-8", "PYTHONUTF8": "1"]
    #if os(Android)
    values["PATH"] = "/system/bin"
    values["LD_LIBRARY_PATH"] = tools.bundled.path
    values["ANDROID_ROOT"] = "/system"
    values["ANDROID_DATA"] = "/data"
    // Where the app runs scripts for sites: see javascript.c.
    values["SWIRL_SCRIPTS"] = Self.scripts
    values["SSL_CERT_FILE"] = ProcessInfo.processInfo.environment["URLSessionCertificateAuthorityInfoFile"]
    #endif
    return values
  }
  #if os(Android)
  /// The name of the socket that runs scripts. Only processes of this app are answered.
  public static let scripts = "app.bitrig.swirl.scripts"
  #endif

  /// Runs yt-dlp. If it fails in a way that a newer version might fix, and there is one, tries again.
  private func ytdlp(
    _ arguments: [String], folder: URL?, handle: ProcessHandle, line: (@Sendable (String) -> Void)?
  ) async throws -> Command.Result {
    let all = YTDLP.common(tools: tools, cache: cache) + arguments
    func run() async throws -> Command.Result {
      let ytdlp = try await tools.ytdlp()
      return try await Command.start(ytdlp.tool, ytdlp.arguments + all, environment: environment(.web(folder)), folder: folder, handle: handle, line: line)
    }
    var result = try await run()
    if result.status != 0, !handle.wasCancelled, case .other = YTDLP.error(from: result.errors), await tools.updateAfterFailure() {
      result = try await run()
    }
    if handle.wasCancelled { throw MediaError.cancelled }
    return result
  }

  public func info(for link: String) async throws -> MediaInfo {
    guard let url = YTDLP.webURL(link) else { throw MediaError.invalidURL }
    let id = "info-" + UUID().uuidString
    let handle = begin(id)
    defer { running[id] = nil }
    let result = try await ytdlp(YTDLP.infoArguments(url), folder: nil, handle: handle, line: nil)
    guard result.status == 0 else { throw YTDLP.error(from: result.errors) }
    var info = try YTDLP.info(from: result.output)
    if info.entries.isEmpty, !info.isLive {
      let lookup = UUID().uuidString
      try? FileManager.default.createDirectory(at: lookups, withIntermediateDirectories: true)
      if (try? result.output.write(to: lookups.appending(path: lookup))) != nil { info.lookup = lookup }
    }
    return info
  }

  /// A saved lookup, unless it's old enough that the site's download links may have expired.
  private func details(_ lookup: String?) -> URL? {
    guard let lookup, let name = UUID(uuidString: lookup)?.uuidString else { return nil }
    let file = lookups.appending(path: name)
    guard let saved = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate,
      Date.now.timeIntervalSince(saved) < 60 * 60
    else { return nil }
    return file
  }

  /// Lookups are only useful for a while. Called when the service starts.
  func removeOldLookups() {
    for file in (try? FileManager.default.contentsOfDirectory(at: lookups, includingPropertiesForKeys: nil)) ?? []
    where details(file.lastPathComponent) == nil { try? FileManager.default.removeItem(at: file) }
  }

  /// Downloads into a folder of its own and returns the finished file. Starting the same job again
  /// continues where it stopped.
  public func download(_ job: MediaJob, events: @escaping @Sendable (MediaEvent) -> Void) async throws -> URL {
    guard let url = YTDLP.webURL(job.url) else { throw MediaError.invalidURL }
    let id = job.id
    let folder = try self.folder(for: id)
    let handle = begin(id)
    defer { if running[id] === handle { running[id] = nil } }
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    Self.removeUnfinishedConversion(in: folder, job)

    let output = OutputReader { update in
      switch update {
      case .progress(let progress): events(.downloading(id: id, progress))
      case .processing: events(.converting(id: id))
      }
    }
    func run(_ job: MediaJob, details: URL?) async throws -> Command.Result {
      try await ytdlp(
        YTDLP.downloadArguments(job, url: url, folder: folder, details: details), folder: folder, handle: handle, line: { output.read($0) })
    }
    let saved = details(job.lookup)
    var job = job, result = try await run(job, details: saved)
    if result.status != 0, let converting = YTDLP.converting(job, after: result.errors) {
      job = converting
      Self.removeEmptyFiles(in: folder)
      result = try await run(job, details: saved)
    }
    // A site may refuse links from an earlier lookup, so look the video up afresh before giving up.
    if saved != nil, result.status != 0 {
      Self.removeEmptyFiles(in: folder)
      result = try await run(job, details: nil)
    }
    guard result.status == 0 else { throw YTDLP.error(from: result.errors) }
    guard let file = Self.finishedFile(in: folder) else { throw MediaError.other("The download finished without a file.") }
    return file
  }

  // MARK: Without saving

  /// Starts a download whose file is read from the returned handle while it's made, and never saved here.
  /// When the handle ends, `finishStream` tells whether that was the whole file.
  public func stream(_ job: MediaJob, events: @escaping @Sendable (MediaEvent) -> Void) async throws -> (file: FileHandle, name: String, size: Int64?) {
    guard let url = YTDLP.webURL(job.url) else { throw MediaError.invalidURL }
    guard UUID(uuidString: job.id) != nil else { throw MediaError.other("Invalid download.") }
    let id = job.id
    let handle = begin(id)
    defer { if running[id] === handle { running[id] = nil } }

    // yt-dlp picks the formats first. What it says about them is all that's written down, for a moment.
    let choose = MediaPipeline.selection(job) + ["--no-playlist", "--playlist-items", "1", "--dump-single-json"]
    let saved = details(job.lookup)
    var chosen = try await ytdlp(
      choose + (saved.map { ["--load-info-json", $0.path] } ?? ["--", url.absoluteString]), folder: nil, handle: handle, line: nil)
    if saved != nil, chosen.status != 0 { chosen = try await ytdlp(choose + ["--", url.absoluteString], folder: nil, handle: handle, line: nil) }
    guard chosen.status == 0 else { throw YTDLP.error(from: chosen.errors) }
    guard let selection = try? JSONDecoder().decode(MediaPipeline.Selection.self, from: chosen.output) else {
      throw MediaError.other("yt-dlp returned something unexpected.")
    }
    let pipeline = MediaPipeline(job, selection)
    try FileManager.default.createDirectory(at: lookups, withIntermediateDirectories: true)
    let details = lookups.appending(path: id)
    try chosen.output.write(to: details)

    let output = OutputReader { update in
      if case .progress(let progress) = update { events(.downloading(id: id, progress)) }
    }
    let total = selection.parts.compactMap { Int64(claimed: $0.filesize) }.reduce(0, +)
    if total > 0 { output.read(OutputParser.total + "\(total)") }
    let common = YTDLP.common(tools: tools, cache: cache) + YTDLP.progressArguments(job)
    let ytdlp = try await tools.ytdlp()
    #if os(iOS)
    // There, FFmpeg does one thing at a time, and that's joining them.
    let fragments: [String] = []
    #else
    // FFmpeg fetches videos that come in many small parts: yt-dlp would save each one for a moment.
    let fragments = ["--downloader", "m3u8:ffmpeg", "--downloader", "dash:ffmpeg"]
    #endif
    let sources = pipeline.formats.map { format in
      ProcessChain.Step(
        tool: ytdlp.tool,
        arguments: ytdlp.arguments + common + fragments + ["--format", format, "--output", "-", "--load-info-json", details.path],
        environment: environment(.web(nil)))
    }
    let join = pipeline.conversion.map { conversion in
      ProcessChain.Step(
        tool: tools.safeFFmpeg,
        arguments: ["-hide_banner", "-loglevel", "error", "-nostdin", "-y"] + pipeline.formats.indices.flatMap { ["-i", "pipe:\(3 + $0)"] }
          + conversion + ["pipe:1"], environment: environment(.none))
    }
    if handle.wasCancelled { throw MediaError.cancelled }
    let chain = try ProcessChain(
      sources: sources, join: join, folder: FileManager.default.temporaryDirectory, line: { output.read($0) })
    chains[id] = chain
    return (chain.output, pipeline.name, pipeline.size)
  }

  /// Waits until everything that made a stream has ended, and throws if it didn't end well.
  public func finishStream(_ id: String) async throws {
    guard let chain = chains[id] else { throw MediaError.cancelled }
    let problem = await chain.problem()
    chains[id] = nil
    try? FileManager.default.removeItem(at: lookups.appending(path: id))
    guard let problem else { return }
    if problem.wasCancelled { throw MediaError.cancelled }
    // yt-dlp's reason explains more than FFmpeg's, unless it only noticed that FFmpeg was gone.
    let reason = problem.texts.first { $0.contains("ERROR:") && !$0.contains("Broken pipe") }
    throw YTDLP.error(from: reason ?? problem.texts.last { !$0.isEmpty } ?? "")
  }

  private func begin(_ id: String) -> ProcessHandle {
    let handle = ProcessHandle()
    running[id] = handle
    return handle
  }

  public func cancel(_ id: String) {
    running[id]?.cancel()
    chains[id]?.cancel()
  }

  /// Stops looking up links, for when the person closes the sheet.
  public func cancelLookups() { for (id, handle) in running where id.hasPrefix("info-") { handle.cancel() } }

  public func cancelAll() {
    for handle in running.values { handle.cancel() }
    for chain in chains.values { chain.cancel() }
    #if os(macOS)
    for id in players.keys { stopPlaying(id) }
    #endif
  }

  #if os(macOS)
  // MARK: Playing

  /// What's in a file that the app serves on this Mac.
  public func look(at address: String) async throws -> MediaShape {
    guard let url = URL(string: address), url.scheme == "http", url.host() == "127.0.0.1" else { throw MediaError.invalidURL }
    // It says so and then complains that there's nothing to do.
    let result = try await Command.start(
      tools.safeFFmpeg, ["-hide_banner", "-nostdin"] + MediaShape.input + ["-i", url.absoluteString], environment: environment(.local(url)), folder: nil, handle: nil, line: nil)
    let shape = MediaShape(description: result.errors)
    guard shape.picture != nil || shape.sound != nil else { throw MediaError.notMedia }
    return shape
  }

  /// Starts to put part of a file into a wrapper that Apple's player knows, as fast as it's read.
  public func play(_ job: PlaybackJob) throws -> FileHandle {
    guard job.isLocal else { throw MediaError.invalidURL }
    let process = Process(), output = Pipe(), id = job.id
    process.executableURL = tools.safeFFmpeg
    process.arguments = job.arguments
    process.environment = environment(.local(job.address))
    process.standardInput = FileHandle.nullDevice
    process.standardOutput = output
    process.standardError = FileHandle.nullDevice
    process.terminationHandler = { [weak self] _ in Task { await self?.playingEnded(id) } }
    try process.run()
    players[id] = process
    return output.fileHandleForReading
  }

  private func playingEnded(_ id: String) { players[id] = nil }

  /// It has nothing to tidy up, and may be waiting for someone to read.
  public func stopPlaying(_ id: String) { if let process = players.removeValue(forKey: id), process.isRunning { kill(process.processIdentifier, SIGKILL) } }
  #endif

  /// What has arrived of a download, for playing it before the rest is there. Nil if that isn't possible yet, or never.
  public func partial(_ id: String) -> (file: FileHandle, name: String)? {
    guard let folder = try? folder(for: id), let part = PartialMedia.find(in: folder), let file = try? FileHandle(forReadingFrom: part.file) else { return nil }
    return (file, part.name)
  }

  /// Deletes what a job left behind.
  public func discard(_ id: String) {
    guard let folder = try? folder(for: id) else { return }
    try? FileManager.default.removeItem(at: folder)
  }

  /// Job identifiers become folder names, so nothing but a UUID is accepted.
  private func folder(for id: String) throws -> URL {
    guard let uuid = UUID(uuidString: id) else { throw MediaError.other("Invalid download.") }
    return downloads.appending(path: uuid.uuidString)
  }

  /// Removes folders of downloads that aren't on the list anymore, such as when the app was closed right after removing one.
  public func keepOnly(_ ids: Set<String>) {
    let known = Set(ids.compactMap { UUID(uuidString: $0)?.uuidString })
    for item in (try? FileManager.default.contentsOfDirectory(at: downloads, includingPropertiesForKeys: nil)) ?? []
    where !known.contains(item.lastPathComponent) && running[item.lastPathComponent] == nil { try? FileManager.default.removeItem(at: item) }
  }

  /// A conversion that was cut off, by a pause or a crash, leaves the beginning of its file under the final name, and yt-dlp would
  /// take that for the whole one. It only deletes what it converts from once that's complete, so if both are there, it isn't.
  static func removeUnfinishedConversion(in folder: URL, _ job: MediaJob) {
    let others: Set = ["jpg", "jpeg", "png", "webp", "gif", "vtt", "srt", "ass", "ttml", "json", "description", "part", "ytdl", "temp", ""]
    let files = ((try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [])
      .filter { !others.contains($0.pathExtension.lowercased()) && !$0.lastPathComponent.contains(".part-") }
    // When the kind stays the same, it puts the first file aside under this name.
    for file in files {
      let name = file.deletingPathExtension()
      guard name.pathExtension == "orig" else { continue }
      let original = name.deletingPathExtension().appendingPathExtension(file.pathExtension)
      try? FileManager.default.removeItem(at: original)
      try? FileManager.default.moveItem(at: file, to: original)
      return
    }
    // From the last step to the first: only the one it was working on isn't complete.
    for kind in job.options.conversions {
      for file in files where file.pathExtension == kind {
        let name = file.deletingPathExtension().lastPathComponent
        guard files.contains(where: { $0 != file && $0.deletingPathExtension().lastPathComponent == name }) else { continue }
        try? FileManager.default.removeItem(at: file)
        return
      }
    }
  }

  /// What a failed conversion leaves behind. yt-dlp would take it for the finished file the next time.
  static func removeEmptyFiles(in folder: URL) {
    for file in (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.fileSizeKey])) ?? [] where size(file) == 0 {
      try? FileManager.default.removeItem(at: file)
    }
  }

  static func finishedFile(in folder: URL) -> URL? {
    let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey])) ?? []
    return files.filter { !["part", "ytdl", "temp"].contains($0.pathExtension) && !$0.lastPathComponent.contains(".part-") }
      .max { size($0) < size($1) }
  }

  private static func size(_ url: URL) -> Int { (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0 }
}

/// Parses output lines and passes on at most four progress updates a second.
private final class OutputReader: @unchecked Sendable {
  private let lock = NSLock()
  private let report: @Sendable (OutputParser.Update) -> Void
  private var parser = OutputParser()
  private var lastReport = Date.distantPast

  init(_ report: @escaping @Sendable (OutputParser.Update) -> Void) { self.report = report }

  func read(_ line: String) {
    lock.lock()
    let update = parser.parse(line)
    var passes = update != nil
    if case .progress = update {
      passes = Date.now.timeIntervalSince(lastReport) >= 0.25
      if passes { lastReport = .now }
    }
    lock.unlock()
    if passes, let update { report(update) }
  }
}
