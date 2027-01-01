import AVFoundation
import AVKit
import CloudStorage
import MediaKit
import MediaPlayer
import Observation
import SwiftUI
import TorrentEngine

/// Plays something, wherever it comes from, and knows what's worth showing about it.
@Observable
@MainActor
final class PlayerModel {
  enum Trouble: Equatable {
    /// It arrives fine, but iOS doesn't know the format.
    case format
    case stopped(String)
  }

  private(set) var player: AVPlayer?
  private(set) var isBuffering = true
  private(set) var isPlaying = false
  private(set) var trouble: Trouble?
  private(set) var duration: Double = 0
  private(set) var time: Double = 0
  /// How far it's loaded, in seconds.
  private(set) var loaded: Double = 0
  /// For torrents: how much has arrived from the start.
  private(set) var buffered: Int64 = 0
  private(set) var address: URL?
  /// While a finger moves through it, this follows the finger instead of the player.
  var scrubbing: Double?

  private(set) var subtitles: [AVMediaSelectionOption] = []
  private(set) var languages: [AVMediaSelectionOption] = []
  private(set) var subtitle: AVMediaSelectionOption?
  private(set) var language: AVMediaSelectionOption?
  var rate: Float = 1 {
    didSet {
      player?.defaultRate = rate
      if isPlaying { player?.rate = rate }
    }
  }

  @ObservationIgnored private let request: StreamRequest
  @ObservationIgnored private let app: AppModel
  @ObservationIgnored private var observer: Any?
  @ObservationIgnored private var watching: Task<Void, Never>?
  @ObservationIgnored private var cloudAddress: URL?
  /// The store whose player served `cloudAddress`: this device's, or the shown server's copy (ServerMirror.swift).
  @ObservationIgnored private var playbackCloud: CloudStore?
  /// The shown server's copy of its stores, while what plays comes from there: closing lets go of it through the copy.
  @ObservationIgnored private var playbackMirror: ServerMirror?
  /// What the shown server converts it to, for one of its files (ServerMirror+Converting.swift).
  private(set) var conversion: ServerConversion?
  /// The quality the server converts to while it plays, which a new start keeps, or nil for the file as it is.
  @ObservationIgnored private var convertsTo: ServerQuality?
  /// How far the converted stream reaches so far, in its own seconds.
  @ObservationIgnored private var converted: Double = 0
  @ObservationIgnored private var lastRestart: Date?

  init(_ request: StreamRequest, app: AppModel) {
    self.request = request
    self.app = app
  }

  var isAudio: Bool { request.isAudio }

  /// The video and audio it plays from: the shown server's while one is, otherwise this device's.
  private var shownMedia: MediaStore { app.store.remote == nil ? app.media : app.store.servers?.mirror?.media ?? app.media }

  /// Whether what it plays is still in the app. A file that's open could be played on after it was deleted, from the Lock Screen as well.
  var isListed: Bool {
    switch request.source {
    case .file(let url): FileManager.default.fileExists(atPath: url.path)
    case .torrent(let id, _): app.store.torrents.contains { $0.id.rawValue == id }
    case .media(let id): shownMedia.items.contains { $0.id == id }
    case .cloud(let location, _): app.cloud.account(location.account) != nil || app.store.servers?.mirror?.cloud.account(location.account) != nil
    }
  }

  // MARK: Opening

  func open() async {
    let position = time
    trouble = nil
    isBuffering = true
    try? AVAudioSession.sharedInstance().setCategory(.playback, mode: isAudio ? .default : .moviePlayback)
    try? AVAudioSession.sharedInstance().setActive(true)
    await prepareConversion()
    if let quality = convertsTo, conversion != nil { return await convert(quality, from: position) }
    do {
      switch request.source {
      case .file(let url): try await play(url)
      case .torrent(let raw, let file):
        let id = TorrentID(rawValue: raw), session = app.store.session
        if app.store.remote != nil {
          // The server's file, read through the connection with seeking (ServerMirror.swift).
          guard let mirror = app.store.servers?.mirror else { throw ServerLinkError.unavailable }
          let size = await app.store.details(for: id)?.files.first { $0.index == file }?.length
          if let cloudAddress { mirror.stopPlaying(cloudAddress) }
          let url = try await mirror.playTorrent(id, file: file, size: size)
          cloudAddress = url
          playbackCloud = mirror.cloud
          playbackMirror = mirror
          try await play(url, buffer: 20)
          break
        }
        await session.prioritizeForPlayback(id, file: file, offset: 0)
        // A finished file needs no server in between.
        if let done = await app.store.details(for: id)?.files.first(where: { $0.index == file }), done.progress >= 1,
          let url = await session.fileURL(for: id, file: file)
        {
          try await play(url)
        } else if let url = await session.streamURL(for: id, file: file) {
          try await play(url, buffer: 20)
        }
      case .media(let id): try await playFromSite(id)
      case .cloud(let location, let size): try await playFromCloud(location, size: size)
      }
      if position > 1 { await player?.seek(to: CMTime(seconds: position, preferredTimescale: 600)) }
    } catch is CancellationError {
    } catch let error as MediaError {
      trouble = .stopped(error.message)
    } catch {
      trouble = .stopped(error.localizedDescription)
    }
    watch()
  }

  private func play(_ url: URL, buffer: Double = 0) async throws {
    address = url
    let asset = try await PlayerAsset.make(for: url)
    guard (try? await asset.load(.isPlayable)) == true else {
      // A server's video plays from the server's copy of the cloud, which knows why it stopped.
      if let cloudAddress, let reason = await (playbackCloud ?? app.cloud).playback.problem(at: cloudAddress) { throw reason }
      trouble = .format
      return
    }
    try Task.checkCancellation()
    let item = AVPlayerItem(asset: asset)
    item.preferredForwardBufferDuration = buffer
    let player = AVPlayer(playerItem: item)
    player.allowsExternalPlayback = true
    self.player = player
    observer = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 4), queue: .main) { [weak self] now in
      MainActor.assumeIsolated { self?.tick(now) }
    }
    player.play()
    duration = (try? await asset.load(.duration).seconds).flatMap { $0.isFinite ? $0 : nil } ?? 0
    await loadChoices(asset, item)
    updateNowPlaying()
    listenToRemote()
  }

  private func playFromSite(_ id: String) async throws {
    let media = shownMedia
    playbackMirror = media === app.media ? nil : app.store.servers?.mirror
    // An address from an earlier lookup may have expired, so the second try asks for a new one.
    for isRetry in [false, true] {
      let url = try await media.stream(for: id)
      try await play(url, buffer: 15)
      if trouble == nil { return }
      media.forgetStream(for: id)
      if isRetry { return }
      // The first one is let go of before the next, also on the server.
      stop(url, in: media)
      trouble = nil
    }
  }

  /// Lets go of an address that a store served: through the server's copy for what's the server's, which ends it there too.
  private func stop(_ url: URL, in media: MediaStore) {
    if let playbackMirror { playbackMirror.stopPlaying(url) } else { media.stopStream(url) }
  }

  private func playFromCloud(_ location: CloudLocation, size: Int64?) async throws {
    // A connection of the shown server's plays through it; its credentials stay there.
    let mirror = app.store.servers?.mirror.flatMap { $0.cloud.account(location.account) != nil ? $0 : nil }
    let cloud = mirror?.cloud ?? app.cloud
    await cloud.load()
    guard let drive = cloud.drive(location.account) else { throw CloudError.connectionRemoved }
    var size = size
    if size == nil { size = try await drive.list(CloudPath.parent(location.path)).first { $0.path == location.path }?.size }
    if let cloudAddress { letGo(cloudAddress) }
    let url = try await cloud.playback.address(for: CloudItem(path: location.path, isFolder: false, size: size), on: drive)
    cloudAddress = url
    playbackCloud = cloud
    playbackMirror = mirror
    try await play(url, buffer: 30)
  }

  /// Lets go of what a cloud store's player served: through the server's copy for what's the server's, which ends it there too.
  private func letGo(_ address: URL) {
    if let playbackMirror { return playbackMirror.stopPlaying(address) }
    Task { [app, playbackCloud] in await (playbackCloud ?? app.cloud).playback.stop(address) }
  }

  func close() {
    watching?.cancel()
    if let observer { player?.removeTimeObserver(observer) }
    observer = nil
    player?.pause()
    player?.replaceCurrentItem(with: nil)
    player = nil
    MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
    let remote = MPRemoteCommandCenter.shared()
    for command in [remote.playCommand, remote.pauseCommand, remote.skipForwardCommand, remote.skipBackwardCommand, remote.changePlaybackPositionCommand] {
      command.removeTarget(nil)
    }
    if let cloudAddress { letGo(cloudAddress) }
    if case .media = request.source, let address { stop(address, in: app.media) }
    conversion?.stop()
    try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
  }

  // MARK: Following along

  private func tick(_ now: CMTime) {
    let own = now.seconds.isFinite ? now.seconds : 0
    // A converted stream begins where it was asked to in the film, and shows the film's own time.
    time = conversion?.filmTime(own) ?? own
    if let item = player?.currentItem {
      if let end = item.loadedTimeRanges.map(\.timeRangeValue).first(where: { $0.containsTime(now) })?.end.seconds { loaded = conversion?.filmTime(end) ?? end }
      if let playing = conversion?.playing {
        let reach = item.seekableTimeRanges.map(\.timeRangeValue).last?.end.seconds ?? 0
        converted = reach.isFinite ? max(reach, 0) : 0
        duration = playing.length ?? max(playing.start + converted, duration)
      } else {
        let length = item.duration.seconds
        if length.isFinite, length > 0 { duration = length }
      }
    }
  }

  private func watch() {
    watching?.cancel()
    watching = Task { [weak self] in
      while !Task.isCancelled {
        guard let self else { return }
        let status = self.player?.timeControlStatus
        // The player is paused while the server begins to convert, which can take a while.
        self.isBuffering =
          self.trouble == nil && (self.conversion?.isStarting == true || (status ?? .waitingToPlayAtSpecifiedRate) == .waitingToPlayAtSpecifiedRate)
        self.isPlaying = status == .playing || (status == .waitingToPlayAtSpecifiedRate && self.player?.rate ?? 0 > 0)
        if case .torrent(let id, let file) = self.request.source {
          self.buffered = await self.app.store.session.bufferedBytes(for: TorrentID(rawValue: id), file: file, from: 0)
        }
        if self.trouble == nil, let playing = self.conversion?.playing, self.player?.currentItem?.status == .failed {
          await self.restartConversion(playing)
        }
        if self.trouble == nil, self.isBuffering || self.player?.currentItem?.status == .failed, let address = self.cloudAddress,
          let reason = await (self.playbackCloud ?? self.app.cloud).playback.problem(at: address)
        {
          self.trouble = .stopped(reason.localizedDescription)
          self.player?.pause()
        }
        try? await Task.sleep(for: .milliseconds(300))
      }
    }
  }

  // MARK: Controls

  func togglePlaying() {
    guard let player else { return }
    if isPlaying {
      player.pause()
      isPlaying = false
    } else {
      // From the end, playing again means from the start.
      if duration > 0, time >= duration - 0.5 { player.seek(to: .zero) }
      player.play()
      isPlaying = true
    }
    updateNowPlaying()
  }

  func skip(_ seconds: Double) { seek(to: time + seconds) }

  func seek(to seconds: Double, isExact: Bool = false) {
    let target = min(max(seconds, 0), max(duration - 0.1, 0))
    time = target
    if let conversion, let playing = conversion.playing {
      // Outside what's converted so far, the server starts again from there.
      guard conversion.reaches(target, converted: converted) else {
        Task { await convert(playing.quality, from: target) }
        return
      }
      let slack = isExact ? CMTime.zero : CMTime(seconds: 0.4, preferredTimescale: 600)
      player?.seek(to: CMTime(seconds: target - playing.start, preferredTimescale: 600), toleranceBefore: slack, toleranceAfter: slack)
      return updateNowPlaying()
    }
    let slack = isExact ? CMTime.zero : CMTime(seconds: 0.4, preferredTimescale: 600)
    player?.seek(to: CMTime(seconds: target, preferredTimescale: 600), toleranceBefore: slack, toleranceAfter: slack)
    updateNowPlaying()
  }

  // MARK: Converting on the server

  /// What the shown server converts it to, for a file of the server's (ServerMirror+Converting.swift).
  private func prepareConversion() async {
    guard conversion == nil, let mirror = app.store.servers?.mirror else { return }
    let made: ServerConversion? =
      switch request.source {
      case .torrent(let id, let file) where app.store.remote != nil: ServerConversion.torrent(TorrentID(rawValue: id), file: file, isAudio: isAudio)
      case .media(let id) where app.store.remote != nil: ServerConversion.media(id, isAudio: isAudio)
      case .cloud(let location, _) where mirror.cloud.account(location.account) != nil: ServerConversion.cloud(location, isAudio: isAudio)
      default: nil
      }
    conversion = made
    await made?.ask(mirror)
  }

  /// Plays it as the server converts it, in a quality and from a point of the film, or as it is again with nil.
  func convert(_ quality: ServerQuality?, from start: Double? = nil) async {
    guard let conversion else { return }
    convertsTo = quality
    // What plays now stops first, also on the way back to the file as it is, so that it isn't heard under the next one.
    if let observer { player?.removeTimeObserver(observer) }
    observer = nil
    player?.pause()
    guard let quality else {
      conversion.stop()
      converted = 0
      return await open()
    }
    let position = start ?? time
    trouble = nil
    isBuffering = true
    do {
      let made = try await conversion.play(quality, from: position)
      // What played before goes, here and on the server.
      if let cloudAddress {
        letGo(cloudAddress)
        self.cloudAddress = nil
      }
      converted = 0
      try await play(made.address, buffer: 20)
      time = made.start
    } catch is CancellationError {
    } catch {
      trouble = .stopped(error.localizedDescription)
    }
    watch()
  }

  /// A converted stream stopped, such as at a part the server let go of after seeking far back: it converts again from here,
  /// once, and says what's wrong if that stops too.
  private func restartConversion(_ playing: ServerConvertedPlay) async {
    if let last = lastRestart, Date().timeIntervalSince(last) < 15 {
      trouble = .stopped(player?.currentItem?.error?.localizedDescription ?? String(localized: "The server couldn’t convert this file."))
      player?.pause()
      return
    }
    lastRestart = Date()
    await convert(playing.quality, from: time)
  }

  private func loadChoices(_ asset: AVAsset, _ item: AVPlayerItem) async {
    if let group = try? await asset.loadMediaSelectionGroup(for: .legible) {
      subtitles = AVMediaSelectionGroup.playableMediaSelectionOptions(from: group.options)
      subtitle = item.currentMediaSelection.selectedMediaOption(in: group)
    }
    if let group = try? await asset.loadMediaSelectionGroup(for: .audible) {
      languages = AVMediaSelectionGroup.playableMediaSelectionOptions(from: group.options)
      language = item.currentMediaSelection.selectedMediaOption(in: group)
    }
  }

  func choose(subtitle option: AVMediaSelectionOption?) {
    subtitle = option
    select(option, for: .legible)
  }

  func choose(language option: AVMediaSelectionOption?) {
    language = option
    select(option, for: .audible)
  }

  private func select(_ option: AVMediaSelectionOption?, for kind: AVMediaCharacteristic) {
    guard let item = player?.currentItem else { return }
    Task { if let group = try? await item.asset.loadMediaSelectionGroup(for: kind) { item.select(option, in: group) } }
  }

  // MARK: Lock Screen

  private func updateNowPlaying() {
    MPNowPlayingInfoCenter.default().nowPlayingInfo = [
      MPMediaItemPropertyTitle: request.name, MPMediaItemPropertyPlaybackDuration: duration,
      MPNowPlayingInfoPropertyElapsedPlaybackTime: time, MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? Double(rate) : 0,
    ]
  }

  private func listenToRemote() {
    let remote = MPRemoteCommandCenter.shared()
    remote.skipForwardCommand.preferredIntervals = [10]
    remote.skipBackwardCommand.preferredIntervals = [10]
    func on(_ command: MPRemoteCommand, _ action: @escaping @MainActor (PlayerModel, MPRemoteCommandEvent) -> Void) {
      command.removeTarget(nil)
      command.addTarget { [weak self] event in
        MainActor.assumeIsolated {
          guard let self else { return .commandFailed }
          action(self, event)
          return .success
        }
      }
    }
    on(remote.playCommand) { model, _ in if !model.isPlaying { model.togglePlaying() } }
    on(remote.pauseCommand) { model, _ in if model.isPlaying { model.togglePlaying() } }
    on(remote.skipForwardCommand) { model, _ in model.skip(10) }
    on(remote.skipBackwardCommand) { model, _ in model.skip(-10) }
    on(remote.changePlaybackPositionCommand) { model, event in
      if let event = event as? MPChangePlaybackPositionCommandEvent { model.seek(to: event.positionTime) }
    }
  }
}

/// The picture itself, with Picture in Picture.
struct PlayerSurface: UIViewRepresentable {
  let player: AVPlayer
  let fills: Bool
  let pip: PictureInPicture

  final class LayerView: UIView {
    override static var layerClass: AnyClass { AVPlayerLayer.self }
    var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
  }

  func makeUIView(context: Context) -> LayerView {
    let view = LayerView()
    view.playerLayer.player = player
    view.playerLayer.videoGravity = fills ? .resizeAspectFill : .resizeAspect
    pip.attach(view.playerLayer)
    return view
  }

  func updateUIView(_ view: LayerView, context: Context) {
    if view.playerLayer.player !== player { view.playerLayer.player = player }
    view.playerLayer.videoGravity = fills ? .resizeAspectFill : .resizeAspect
  }

  static func dismantleUIView(_ view: LayerView, coordinator: ()) { view.playerLayer.player = nil }
}

@Observable
@MainActor
final class PictureInPicture {
  @ObservationIgnored private var controller: AVPictureInPictureController?
  private(set) var isPossible = false

  func attach(_ layer: AVPlayerLayer) {
    guard AVPictureInPictureController.isPictureInPictureSupported() else { return }
    controller = AVPictureInPictureController(playerLayer: layer)
    controller?.canStartPictureInPictureAutomaticallyFromInline = true
    isPossible = controller != nil
  }

  func toggle() {
    guard let controller else { return }
    if controller.isPictureInPictureActive { controller.stopPictureInPicture() } else { controller.startPictureInPicture() }
  }
}

/// The system's AirPlay button.
struct AirPlayButton: UIViewRepresentable {
  func makeUIView(context: Context) -> AVRoutePickerView {
    let view = AVRoutePickerView()
    view.tintColor = .white
    view.activeTintColor = .systemBlue
    view.prioritizesVideoDevices = true
    return view
  }
  func updateUIView(_ view: AVRoutePickerView, context: Context) {}
}

/// The phone's own volume. Its slider is the only thing that may change it, so one is kept out of sight, which
/// also keeps the system's volume display away.
struct SystemVolume: UIViewRepresentable {
  static let shared = MPVolumeView(frame: .zero)

  static var value: Float {
    get { AVAudioSession.sharedInstance().outputVolume }
    set { (shared.subviews.first { $0 is UISlider } as? UISlider)?.value = newValue }
  }

  func makeUIView(context: Context) -> MPVolumeView { Self.shared }
  func updateUIView(_ view: MPVolumeView, context: Context) {}
}
