#if os(Android)
import Android
#elseif os(Linux)
import Glibc
#endif
import CloudStorage
import Foundation
import Synchronization
import TorrentEngine

/// The engine for a program that hosts it outside Android, such as Swirl Server on Linux: the same models wired the same
/// way, with the same start options, calls and events as Android's app has ("Android bridge" in Docs/MOBILE.md), in Swift
/// instead of JNI. Exports.swift is Android's host. The main actor has to run, as it does in an `async` `main`.
public enum EngineHost {
  /// Takes every event: its name and its JSON. Mostly on the main actor, but not always.
  public typealias Events = @Sendable (_ name: String, _ json: Data) -> Void

  private static let events = Mutex<Events?>(nil)

  /// Starts the engine, once. `options` is the JSON that Android's app starts it with: `dataDir`, `cacheDir` and `downloadDir`,
  /// and optionally `strings` (the messages in the person's language, by their English text), `language`, `timeZone`,
  /// `caBundle`, `libraryDir` (where the media tools are), `deviceClass` and `connectionCheck`.
  /// - Parameters:
  ///   - keys: Wraps the key of the saved passwords, as Android's Keystore does. Without one, none are saved.
  ///   - events: Where the engine's events go from now on.
  @MainActor
  public static func start(options: Data, keys: (any KeyWrapper)?, events: @escaping Events) throws {
    let options = try JSONDecoder().decode(Engine.Options.self, from: options)
    self.events.withLock { $0 = events }
    Engine.prepare(options)
    DeviceKeys.wrapper = keys
    Engine.start(options)
  }

  /// Calls a method with its arguments, a JSON object. The answer is `{"ok": …}`, or `{"error": {"message", "code", "detail"}}`.
  @MainActor
  public static func call(_ method: String, arguments: Data) async -> Data { await Engine.answer(method, arguments) }

  /// Stops everything, and returns when it has.
  @MainActor
  public static func stop() async { await Engine.stop() }

  static func emit(_ name: String, _ json: Data) { events.withLock { $0 }?(name, json) }
}

extension Engine {
  /// Foundation finds its folders, preferences and certificates through these, so they come before anything reads them.
  nonisolated static func prepare(_ options: Options) {
    setenv("HOME", options.dataDir, 1)
    setenv("TMPDIR", options.cacheDir, 1)
    if let path = options.caBundle { setenv("URLSessionCertificateAuthorityInfoFile", path, 1) }
    if let zone = options.timeZone { setenv("TZ", zone, 1) }
    Localization.use(options.strings ?? [:])
  }

  /// The answer to a call, as JSON.
  static func answer(_ name: String, _ given: Data) async -> Data {
    let result: JSON.Object
    do {
      guard let engine = Engine.current else { throw BridgeError.notRunning }
      result = ["ok": try await engine.call(name, Arguments(given)) ?? NSNull()]
    } catch {
      result = ["error": problem(error)]
    }
    return JSON.data(result)
  }
}
