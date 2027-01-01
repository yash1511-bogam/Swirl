import CloudStorage
import Foundation
import MediaKit
import RemoteKit

/// What `media.playURL` plays: a finished video or song is a file, which this device's own player opens by its path. A host that
/// converts it for a paired device (RemoteKit's RemoteEngine+Converting.swift) asks with `forConverting`, since FFmpeg reads only
/// the one address of the engine's on this device that it's given, never a file: the file is then given out the way one in the
/// cloud is, at an address with a secret of its own (`LocalFile`), until `cloud.stopPlaying` lets go of it.
extension Engine {
  /// `media.playURL` {id, forConverting?} → {url, type?}
  func mediaPlayCall(_ a: Arguments) async throws -> JSON.Object {
    let url = try await media.stream(for: try a.text("id"))
    guard url.isFileURL, a.flag(RemoteConversionRequest.forConverting) else { return address(url) }
    let file = try LocalFile(url)
    return address(try await cloud.playback.address(for: file.item, on: file, isForPlayer: false, type: SharedMedia.type(of: url.lastPathComponent)))
  }
}
