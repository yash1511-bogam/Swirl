import Foundation
import RemoteKit
import ServerCore

/// What remote control can do with Swirl Server: an engine for each person, each with the Android bridge's calls and events
/// (Docs/MOBILE.md), the folders its devices may name, and addresses that play its files on other devices. `Supervisor` is it.
protocol ServerHost: Sendable {
  /// Everyone with an engine, by their place in the settings file.
  var people: [ServerPerson] { get }
  /// A call to a person's engine, answered as the bridge does: `{"ok": …}` or `{"error": {"message", "code"}}`.
  /// `torrent.streamURL`, `media.playURL` and `cloud.playURL` answer with the server's address to play from instead of the
  /// engine's own, which only works on the server: relative to the streaming address, or whole when `[streaming] address`
  /// says where devices reach it.
  func call(user: Int, method: String, arguments: Data) async -> Data
  /// The same call with the engine's own answer, also its addresses on the server itself, which remote control turns into
  /// streams through its connection (RemoteKit's `RemoteEngine`).
  func engineCall(user: Int, method: String, arguments: Data) async -> Data
  /// The server's whole address to play one of the engine's addresses from, with a secret for that file, for players that
  /// can't use remote control's connection, such as a TV: nil unless `[streaming]` listens and its `address` says where.
  func playAddress(user: Int, for url: String) async -> String?
  /// Which events of a person's engine to pass on: `nil` for none, `all` for every one. An engine that starts again is told the
  /// same again.
  func watch(user: Int, events: Set<String>?, all: Bool) async
  /// The streaming endpoint, to be served on another connection as well: a request's head, and where to write.
  func play(_ head: HTTPRequestHead, peer: String, to client: Int32) async
  /// The web page's address to play one of the engine's addresses from, relative to the page: `/play/<secret>/<name>`, which
  /// the web port serves with the session's cookie as well (Docs/REMOTE.md, "Playing").
  func webPlayPath(user: Int, for url: String) async -> String?
  /// What a secret of `/play/` stands for while it works. Whoever guesses too often waits.
  func open(_ secret: String, peer: String) async -> PlayLinks.Link?
  /// What converts files for the apps while they play (RemoteConverting.swift), with the streaming address's limit on how many
  /// conversions run at once.
  var converter: (any RemoteConverter)? { get }
}

/// A person as remote control sees them.
struct ServerPerson: Sendable, Equatable {
  var number: Int
  /// The name from the settings file, which devices pair with. Never logged, never in the numbers.
  var name: String
  /// The folders their devices may name: their downloads (RemoteKit's `FolderRule`).
  var folders: [String]
}

/// The one place where remote control attaches to the server: RemoteKit's `RemoteServer` over TLS (Docs/REMOTE.md,
/// "Linux"), with a handler that calls `ServerHost.engineCall` and states that come from `event`. The server gives it every
/// event of the engines it watches, and stops it before the engines. `RemoteControl` is it.
protocol RemoteAttachment: Sendable {
  func start(_ host: any ServerHost) async throws
  /// An event of a person's engine, as the bridge sends it, on the thread that reads that engine's messages and in their
  /// order. It returns at once.
  func event(user: Int, name: String, json: Data)
  func stop() async
}
