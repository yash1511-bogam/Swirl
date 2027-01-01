import BenchKit
import DownloadKit
import Foundation

/// The engine's process for a web download: DownloadKit as the apps use it, with one file from the run's server. It says
/// when it added the download, when every byte was there, and when the file had passed its check. For a change of network it
/// tells the server that the network is gone, at the share of the file the plan says, and the engine that the network
/// changed, as the apps do when the system tells them (`WebDownloadStore.networkRestored`).
enum WebSubject {
  static func run(_ plan: SubjectPlan, stop: StopSignal) async throws {
    guard let web = plan.web, let url = URL(string: web.url), let digest = hexBytes(web.sha256) else {
      throw SubjectProcess.Failure("Nothing to download")
    }
    let downloads = URL(filePath: plan.downloads)
    let state = URL(filePath: plan.database).deletingLastPathComponent()
    try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)
    var configuration = DownloadEngine.Configuration(folder: state)
    configuration.connectionsPerServer = web.connections
    configuration.connectionsPerDownload = max(configuration.connectionsPerDownload, web.connections)
    let engine = DownloadEngine(configuration: configuration)
    let updates = await engine.updates()
    // The server is on this Mac, which a download only reaches when the person typed its address. aria2 looks for no
    // checksum files, so neither does this one: the SHA-256 is given instead.
    let request = DownloadRequest(
      url: url, destination: .folder(downloads), name: "file.bin", digests: [DownloadDigest(.sha256, digest, from: .byHand)], size: web.size,
      allowsLocalAddresses: true, connections: web.connections, looksForChecksumFile: false)
    SubjectProcess.mark("started")
    _ = try await engine.add(request)
    SubjectProcess.mark("added")

    var hasChanged = web.changeAt == nil
    var isReceived = false
    var outcome: String?
    let deadline = Monotonic.now + UInt64(max(plan.timeout, 1) * 1e9)
    for await event in updates {
      guard case .changed(let status) = event, status.id == request.id else { continue }
      if !hasChanged, let share = web.changeAt, let quiet = web.quietURL.flatMap(URL.init(string:)), Double(status.received) >= share * Double(web.size) {
        hasChanged = true
        // The connections over the old network get nothing more from now on, and the engine hears of it at once.
        _ = try? await URLSession.shared.data(from: quiet)
        await engine.networkChanged(isAvailable: true)
        SubjectProcess.mark("changed", ["received": Double(status.received)])
      }
      // Once every byte is there, the file is checked: that's a change of state, which is said at once.
      if !isReceived, status.received >= web.size || status.state == .checking || status.state == .done {
        isReceived = true
        SubjectProcess.mark("received", ["bytes": Double(status.received)])
      }
      if status.state == .done {
        SubjectProcess.mark("completed", ["bytes": Double(web.size)])
        break
      }
      if status.state == .failed {
        outcome = status.message ?? "The download failed"
        break
      }
      if Monotonic.now > deadline {
        outcome = "It didn't finish within \(Int(plan.timeout)) seconds"
        break
      }
    }
    if let outcome {
      await engine.shutdown()
      throw SubjectProcess.Failure(outcome)
    }
    await stop.wait()
    SubjectProcess.mark("stopping")
    await engine.shutdown()
    SubjectProcess.mark("stopped")
  }

  /// "e3b0c4…" as bytes, or nil if it isn't hexadecimal.
  static func hexBytes(_ text: String) -> Data? {
    guard text.count % 2 == 0, text.count <= 256 else { return nil }
    var bytes = Data()
    var index = text.startIndex
    while index < text.endIndex {
      let next = text.index(index, offsetBy: 2)
      guard let byte = UInt8(text[index..<next], radix: 16) else { return nil }
      bytes.append(byte)
      index = next
    }
    return bytes
  }
}
