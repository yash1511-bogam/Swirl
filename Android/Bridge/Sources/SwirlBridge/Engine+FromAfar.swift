import Foundation
import MediaKit
import NetworkRoute
import TorrentEngine

/// Calls from a paired device that doesn't manage this one, which remote control marks with `internetOnly` when they name
/// addresses (RemoteKit's Rights.swift): a video's page, a torrent or link with its trackers and peers, a tracker, a peer. Such a
/// device can't have this one visit itself or its own network, so all of it has to be on the internet. Here it's checked before
/// anything starts, with names looked up the route's way; what holds after that is where the connections really go, which the
/// relay checks for the media tools and the engine for trackers and peers (TorrentSession+FromAfar.swift). The device hears
/// `localDestination`, in the words of the route's own refusal.
extension Engine {
  /// The argument that says so. Nobody but remote control sets it, and a device that sends it itself only holds itself back.
  static let internetOnly = "internetOnly"

  /// How many hosts one playlist from afar may name. More are refused: a playlist from a site has one or a few.
  static let hostLimit = 64

  /// A video's page from afar: a web address on the internet.
  static func checkFromAfar(media link: String) async throws {
    let text = link.trimmingCharacters(in: .whitespacesAndNewlines)
    guard text.utf8.count <= 8_192, let url = URL(string: text) else { throw RouteError.badDestination }
    try await Nearby.check(url, for: .mediaTools)
  }

  /// What a device from afar sends with a video it adds. The page and every video of a playlist have to be on the internet, each
  /// host checked once. Where it says the video plays from isn't taken, nor a picture that isn't on the web: this device looks the
  /// stream up itself, with the tools kept to the internet (`MediaStore.stream(for:)`).
  static func fromAfar(_ link: String, _ info: MediaInfo) async throws -> MediaInfo {
    var info = info
    info.videoStream = nil
    info.audioStream = nil
    if let picture = info.thumbnail, !MediaStore.isWebAddress(picture) { info.thumbnail = nil }
    var checked = Set<String>()
    for address in [link] + info.entries.map(\.url) {
      let host = URL(string: address.trimmingCharacters(in: .whitespacesAndNewlines))?.host(percentEncoded: false)?.lowercased() ?? address
      // Only a host that wasn't checked yet costs a lookup; the scheme and form of every address are checked all the same.
      guard checked.insert(host).inserted else {
        guard let url = URL(string: address), ["http", "https"].contains(url.scheme?.lowercased()) else { throw RouteError.badDestination }
        continue
      }
      guard checked.count <= hostLimit else { throw RouteError.badDestination }
      try await checkFromAfar(media: address)
    }
    for index in info.entries.indices where info.entries[index].thumbnail.map({ MediaStore.isWebAddress($0) }) == false {
      info.entries[index].thumbnail = nil
    }
    return info
  }
}
