#if os(macOS)
import Foundation

/// How the app talks to its media service, a small helper that only runs while it's needed.
///
/// The app is sandboxed, which rules out running tools like yt-dlp and FFmpeg freely, so this service,
/// which isn't, runs them. It never touches the person's folders: a finished
/// file is handed over as an open file, and the app saves it with its own access.
@objc public protocol MediaServiceProtocol {
  /// Replies with an encoded `MediaInfo`, or an encoded `MediaError`. `way` is an encoded `MediaWay`: the service has no
  /// route of its own, so the tools go out through the app's relay, which applies the app's.
  func info(for link: String, way: Data, reply: @escaping @Sendable (Data?, Data?) -> Void)
  func cancelLookups()
  /// Takes an encoded `MediaJob` and `MediaWay`. Replies with the file and its name, or an encoded `MediaError`.
  func download(_ job: Data, way: Data, reply: @escaping @Sendable (FileHandle?, String?, Data?) -> Void)
  /// Like `download`, but the file is read while it's made and never saved. Replies with it, its name and
  /// its size in bytes, or -1 if that isn't known.
  func stream(_ job: Data, way: Data, reply: @escaping @Sendable (FileHandle?, String?, Int64, Data?) -> Void)
  /// Once a stream has ended, replies with nil if it was the whole file, or an encoded `MediaError`.
  func finishStream(_ id: String, reply: @escaping @Sendable (Data?) -> Void)
  func cancel(_ id: String)
  /// Replies with what has arrived of a download and the name it will have, if it can be played already.
  func partial(_ id: String, reply: @escaping @Sendable (FileHandle?, String?) -> Void)
  /// Deletes a job's files, once the app has saved them or when it's removed.
  func discard(_ id: String)
  /// Deletes the files of all jobs but these, such as ones that were removed just before the app was closed.
  func keepOnly(_ ids: [String])
  /// Replies with an encoded `MediaShape` of a file the app serves on this Mac, or an encoded `MediaError`. `cancel(id)` stops it.
  func look(at address: String, id: String, reply: @escaping @Sendable (Data?, Data?) -> Void)
  /// Takes an encoded `PlaybackJob`. Replies with what the player gets, which is made while it's read, or an encoded `MediaError`.
  func play(_ job: Data, reply: @escaping @Sendable (FileHandle?, Data?) -> Void)
  func stopPlaying(_ id: String)
}

@objc public protocol MediaServiceClient {
  /// Receives an encoded `MediaEvent`.
  func mediaEvent(_ event: Data)
}

/// The service's side of the connection.
public final class MediaServiceListener: NSObject, NSXPCListenerDelegate {
  private let runner: MediaRunner

  public override init() {
    let name = Bundle.main.bundleIdentifier ?? "Swirl.MediaService"
    runner = MediaRunner(
      folder: URL.applicationSupportDirectory.appending(path: name),
      tools: Bundle.main.resourceURL?.appending(path: "Tools") ?? Bundle.main.bundleURL)
    super.init()
    Task { [runner] in
      await runner.tools.removeOldVersions()
      await runner.removeOldLookups()
    }
  }

  public func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
    connection.exportedInterface = NSXPCInterface(with: MediaServiceProtocol.self)
    connection.remoteObjectInterface = NSXPCInterface(with: MediaServiceClient.self)
    connection.exportedObject = MediaServiceSession(runner: runner, connection: connection)
    connection.invalidationHandler = { [runner] in
      // The app is done, or gone: stop everything, give yt-dlp a moment to tidy up, and quit.
      Task {
        await runner.cancelAll()
        for _ in 0..<40 where await runner.isBusy { try? await Task.sleep(for: .milliseconds(100)) }
        exit(0)
      }
    }
    connection.resume()
    return true
  }
}

private final class MediaServiceSession: NSObject, MediaServiceProtocol, @unchecked Sendable {
  private let runner: MediaRunner
  private weak var connection: NSXPCConnection?

  init(runner: MediaRunner, connection: NSXPCConnection) {
    self.runner = runner
    self.connection = connection
  }

  private func send(_ event: MediaEvent) {
    guard let data = try? JSONEncoder().encode(event) else { return }
    (connection?.remoteObjectProxy as? any MediaServiceClient)?.mediaEvent(data)
  }

  private static func encode(_ error: any Error) -> Data? {
    let known = (error as? MediaError) ?? (error is URLError ? .network : .other(error.localizedDescription))
    return try? JSONEncoder().encode(known)
  }

  func info(for link: String, way: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
    Task {
      do {
        let info = try await runner.info(for: link, through: try JSONDecoder().decode(MediaWay.self, from: way))
        reply(try JSONEncoder().encode(info), nil)
      } catch {
        reply(nil, Self.encode(error))
      }
    }
  }

  func cancelLookups() { Task { await runner.cancelLookups() } }

  func download(_ job: Data, way: Data, reply: @escaping @Sendable (FileHandle?, String?, Data?) -> Void) {
    Task {
      do {
        let job = try JSONDecoder().decode(MediaJob.self, from: job), way = try JSONDecoder().decode(MediaWay.self, from: way)
        let file = try await runner.download(job, through: way) { self.send($0) }
        reply(try FileHandle(forReadingFrom: file), file.lastPathComponent, nil)
      } catch {
        reply(nil, nil, Self.encode(error))
      }
    }
  }

  func partial(_ id: String, reply: @escaping @Sendable (FileHandle?, String?) -> Void) {
    Task {
      let part = await runner.partial(id)
      reply(part?.file, part?.name)
      try? part?.file.close()
    }
  }

  func stream(_ job: Data, way: Data, reply: @escaping @Sendable (FileHandle?, String?, Int64, Data?) -> Void) {
    Task {
      do {
        let job = try JSONDecoder().decode(MediaJob.self, from: job), way = try JSONDecoder().decode(MediaWay.self, from: way)
        let result = try await runner.stream(job, through: way) { self.send($0) }
        reply(result.file, result.name, result.size ?? -1, nil)
        // The app has its own copy now. Keeping this one open would hide that the app stopped reading.
        try? result.file.close()
      } catch {
        reply(nil, nil, -1, Self.encode(error))
      }
    }
  }

  func finishStream(_ id: String, reply: @escaping @Sendable (Data?) -> Void) {
    Task {
      do {
        try await runner.finishStream(id)
        reply(nil)
      } catch {
        reply(Self.encode(error))
      }
    }
  }

  func look(at address: String, id: String, reply: @escaping @Sendable (Data?, Data?) -> Void) {
    Task {
      do { reply(try JSONEncoder().encode(try await runner.look(at: address, id: id)), nil) } catch { reply(nil, Self.encode(error)) }
    }
  }

  func play(_ job: Data, reply: @escaping @Sendable (FileHandle?, Data?) -> Void) {
    Task {
      do {
        let file = try await runner.play(try JSONDecoder().decode(PlaybackJob.self, from: job))
        reply(file, nil)
        // As with `stream`: only the app's own copy may stay open.
        try? file.close()
      } catch {
        reply(nil, Self.encode(error))
      }
    }
  }

  func stopPlaying(_ id: String) { Task { await runner.stopPlaying(id) } }
  func cancel(_ id: String) { Task { await runner.cancel(id) } }
  func discard(_ id: String) { Task { await runner.discard(id) } }
  func keepOnly(_ ids: [String]) { Task { await runner.keepOnly(Set(ids)) } }
}
#endif
