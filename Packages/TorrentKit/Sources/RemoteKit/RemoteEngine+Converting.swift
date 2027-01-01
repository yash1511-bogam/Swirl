import Foundation

/// Converting while it plays (Docs/REMOTE.md, "Converting while it plays"): `stream.conversions` says what the host converts to,
/// and a playing method with `convert` and `start` answers with a playlist that the host's converter fills, which the device
/// reads like any stream. Seeking further than what's converted asks again, with another `start`.
extension RemoteEngine {
  static let conversionLimits = RemoteConversion.Limits()

  /// `stream.conversions`: the qualities this host converts to now, none where it can't.
  func conversionOffers() async -> JSONValue {
    let profiles = await converter?.profiles() ?? []
    return .object(["profiles": .array(profiles.prefix(16).map { .string($0) })])
  }

  /// A playing method with `convert`: the engine's address, converted by the host from `start` while it's read.
  func convert(_ call: RemoteCall, _ request: RemoteConversionRequest) async throws -> JSONValue {
    guard let converter else { throw RemoteConversionRequest.cantConvert }
    let offered = await converter.profiles()
    guard !offered.isEmpty else { throw RemoteConversionRequest.cantConvert }
    guard offered.contains(request.profile) else { throw RemoteError.invalidArgument("convert") }
    let device = call.device.id
    let arguments = RemoteConversionRequest.engineArguments(call.arguments)
    let file = call.method + " " + String(decoding: arguments.serialized, as: UTF8.self)
    // This device's conversion of the same file ends first, so that its place is free: seeking begins a new one.
    for earlier in await conversions.entries(of: file, for: device) { await earlier.conversion.stop() }
    let value = try Self.unwrap(await dispatcher(call.method, arguments.serialized))
    guard case .object(var members) = value, let address = members["url"]?.stringValue else { throw RemoteConversionRequest.stillOnTheWebsite }
    // Only what the engine serves on the server itself, which is all that the converter may read: a finished file comes at an
    // address there too (`forConverting`), and what's left is a video that still plays from its website.
    guard let source = RemoteStreamSource(address), case .loopback = source.kind else {
      throw RemoteStreamSource(address) == nil ? RemoteConversionRequest.stillOnTheWebsite : RemoteConversionRequest.failed
    }
    let run: any RemoteConverterRun
    do {
      run = try await converter.start(address, profile: request.profile, from: request.start)
    } catch {
      await letGo(address, opener: call.method)
      throw error
    }
    let id = Data.random(16).hex
    let conversion = RemoteConversion(run: run, profile: request.profile, start: request.start, limits: Self.conversionLimits) { [weak self] in
      await self?.conversionEnded(id)
    }
    do {
      try await conversion.begin()
    } catch {
      await conversion.stop()
      await letGo(address, opener: call.method)
      throw error
    }
    let stream = RemoteStream(id: id, name: RemoteConversion.playlistName, type: RemoteConversion.playlistType)
    let entry = RemoteConversions.Entry(
      device: device, stream: stream, conversion: conversion, address: address, opener: call.method, file: file, opened: Date())
    for replaced in await conversions.add(entry) where replaced.stream.id != id { await replaced.conversion.stop() }
    members["url"] = .string(stream.link)
    members["type"] = .string(RemoteConversion.playlistType)
    members["stream"] = stream.json
    var about: [String: JSONValue] = ["profile": .string(request.profile), "start": JSONValue(request.start)]
    if let length = await conversion.length { about["length"] = JSONValue(length) }
    members["conversion"] = .object(about)
    return .object(members)
  }

  /// Ends a conversion of this device. False when the stream isn't one.
  func endConversion(_ id: String, of device: UUID) async -> Bool {
    guard let entry = await conversions.entry(id, for: device) else { return false }
    await entry.conversion.stop()
    return true
  }

  /// Ends every conversion, once the host stops answering devices: nobody could read them any more.
  public func endConversions() async {
    for entry in await conversions.entries(notOf: []) { await entry.conversion.stop() }
  }

  /// A conversion is over, however it ended: what it converted is let go of.
  func conversionEnded(_ id: String) async {
    guard let entry = await conversions.remove(id) else { return }
    await letGo(entry.address, opener: entry.opener)
  }

  /// A file from the cloud or a video is let go of on the server as well, as the app does when its own player closes. A
  /// torrent's address stays as it is.
  func letGo(_ address: String, opener: String) async {
    guard opener != "torrent.streamURL" else { return }
    _ = await dispatcher("cloud.stopPlaying", JSONValue.object(["url": .string(address)]).serialized)
  }
}
