import Foundation
import Glibc
import RemoteKit
import ServerCore
import Synchronization

/// FFmpeg, started by Swirl's guard (ToolGuard.c) to convert an address of the engine's on this computer (`ConversionProfile`),
/// for the web page's `/play/…?convert=` and for the apps' streams alike. It may read that one address and no file. Its
/// messages name the file, so they go nowhere; for the apps, only the film's length is read from them, and nothing else is kept.
final class ConverterProcess: Sendable {
  let pid: pid_t
  private let output: Int32
  private let ended = Box<Bool>()
  private let length = Box<Double>()
  /// Set once its output is closed, so that a read afterwards can't use a number that's someone else's by then.
  private let isClosed = Mutex(false)

  private init(pid: pid_t, output: Int32, messages: Int32?) {
    self.pid = pid
    self.output = output
    Reaper.watch(pid) { [ended] _ in ended.set(true) }
    if let messages {
      let length = self.length
      let thread = Thread { ConverterProcess.readLength(messages, into: length) }
      thread.stackSize = 256 << 10
      thread.start()
    }
  }

  /// Nil when the guard isn't among the tools, the address isn't the engine's on this computer, or it doesn't start.
  /// - Parameter tellsLength: Whether its messages are read for the film's length.
  static func start(source: String, profile: ConversionProfile, start: Double, threads: Int, tools: String?, tellsLength: Bool = false) -> ConverterProcess? {
    guard let ffmpeg = PlayServer.ffmpeg(tools), let url = URL(string: source), url.host == "127.0.0.1", let port = url.port else { return nil }
    guard let output = try? Posix.pipe() else { return nil }
    var messages: (read: Int32, write: Int32)?
    if tellsLength {
      guard let made = try? Posix.pipe() else {
        close(output.read)
        close(output.write)
        return nil
      }
      messages = made
    }
    let null = Glibc.open("/dev/null", O_RDWR | O_CLOEXEC)
    defer { if null >= 0 { close(null) } }
    let pid: pid_t
    do {
      pid = try Posix.spawn(
        ffmpeg, profile.arguments(source: source, start: start, threads: threads, tellsLength: tellsLength),
        environment: ["PATH=/usr/bin:/bin", "LANG=C.UTF-8", "SWIRL_ADDRESS=localhost:\(port)"],
        descriptors: [(0, null), (1, output.write), (2, messages?.write ?? null)])
    } catch {
      close(output.read)
      close(output.write)
      if let messages {
        close(messages.read)
        close(messages.write)
      }
      return nil
    }
    close(output.write)
    if let messages { close(messages.write) }
    return ConverterProcess(pid: pid, output: output.read, messages: messages?.read)
  }

  /// What it wrote next, at most 256 KB, or nil at the end. It waits for FFmpeg, so it runs on a thread of its own.
  func read() -> Data? {
    guard !isClosed.withLock({ $0 }) else { return nil }
    return Posix.read(output, limit: 256 << 10)
  }

  var hasEnded: Bool { ended.value == true }

  /// The film's length, once its messages said it.
  var filmLength: Double? { length.value }

  /// Only while it runs: once it's collected, its number may be someone else's.
  func terminate(_ signal: Int32 = SIGTERM) {
    if ended.value != true { kill(pid, signal) }
  }

  /// On the thread that reads it, once nothing reads any more.
  func closeOutput() {
    isClosed.withLock { isClosed in
      guard !isClosed else { return }
      isClosed = true
      close(output)
    }
  }

  /// Reads its messages until it ends, and keeps nothing of them but the length, which comes before anything is converted.
  private static func readLength(_ messages: Int32, into length: Box<Double>) {
    var text = Data()
    var isLooking = true
    while let data = Posix.read(messages, limit: 16 << 10) {
      guard isLooking else { continue }
      text.append(data)
      if let seconds = ConversionProfile.length(in: String(decoding: text, as: UTF8.self)) {
        length.set(seconds)
        isLooking = false
      } else if text.count > 64 << 10 {
        isLooking = false
      }
      if !isLooking { text = Data() }
    }
    close(messages)
  }
}

/// What converts files for the apps while they play (RemoteKit's `RemoteConversion`): the same FFmpeg as for the web page,
/// within `[streaming] conversions`, which counts the web page's and the apps' together (`Supervisor.beginStream`).
struct ServerConverter: RemoteConverter {
  let supervisor: Supervisor
  let settings: ServerSettings

  func profiles() async -> [String] {
    guard settings.conversions > 0, PlayServer.ffmpeg(settings.tools) != nil else { return [] }
    return ConversionProfile.all.map(\.name)
  }

  func start(_ address: String, profile name: String, from start: Double) async throws -> any RemoteConverterRun {
    guard let profile = ConversionProfile.named(name) else { throw RemoteError.invalidArgument("convert") }
    guard await supervisor.beginStream(converting: true) else { throw RemoteConversionRequest.busy }
    guard
      let process = ConverterProcess.start(
        source: address, profile: profile, start: start, threads: settings.conversionThreads, tools: settings.tools, tellsLength: true)
    else {
      await supervisor.endStream(converting: true)
      throw RemoteConversionRequest.failed
    }
    return ConverterRun(process: process, supervisor: supervisor)
  }
}

/// One conversion for the apps. Its output is read on a queue of its own, since reading waits for FFmpeg.
final class ConverterRun: RemoteConverterRun {
  private let process: ConverterProcess
  private let supervisor: Supervisor
  private let queue = DispatchQueue(label: "Swirl.conversion", qos: .userInitiated)
  private let stopping = Mutex<Task<Void, Never>?>(nil)

  init(process: ConverterProcess, supervisor: Supervisor) {
    self.process = process
    self.supervisor = supervisor
  }

  func read() async -> Data? {
    await withCheckedContinuation { (continuation: CheckedContinuation<Data?, Never>) in
      queue.async { [process] in continuation.resume(returning: process.read()) }
    }
  }

  func length() async -> Double? { process.filmLength }

  /// Ends FFmpeg, at most seven seconds later with SIGKILL, and then frees its place. Whoever asks again waits for the same.
  func stop() async {
    let task = stopping.withLock { current -> Task<Void, Never> in
      if let current { return current }
      let made = Task { [process, supervisor, queue] in
        process.terminate()
        for step in 0..<140 where !process.hasEnded {
          if step == 100 { process.terminate(SIGKILL) }
          try? await Task.sleep(for: .milliseconds(50))
        }
        // After a read that still waits, which ends with FFmpeg.
        queue.async { process.closeOutput() }
        await supervisor.endStream(converting: true)
      }
      current = made
      return made
    }
    await task.value
  }
}

extension Supervisor {
  nonisolated var converter: (any RemoteConverter)? { ServerConverter(supervisor: self, settings: settings) }
}
