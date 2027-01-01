import AVKit
import CloudStorage
import MediaKit
import NetworkRoute
import SwiftUI
import TorrentEngine

/// Identifies something to play in a player window while it downloads.
struct StreamRequest: Codable, Hashable {
  var torrentID: String
  var fileIndex: Int
  var name: String
  /// Set for a download from the web instead of a torrent.
  var mediaID: String?

  init(torrentID: String, fileIndex: Int, name: String) {
    self.torrentID = torrentID
    self.fileIndex = fileIndex
    self.name = name
  }

  init(media item: MediaItem) {
    self.init(torrentID: "", fileIndex: 0, name: item.title)
    mediaID = item.id
    if item.state == .finished, let location = item.cloud {
      cloud = location
      size = item.totalBytes
    }
  }

  /// A file in cloud storage.
  var cloud: CloudLocation?
  var size: Int64?

  init(cloud item: CloudItem, account: UUID) {
    self.init(torrentID: "", fileIndex: 0, name: item.name)
    cloud = CloudLocation(account: account, path: item.path)
    size = item.size
  }
}

/// macOS's own player view, with its floating controls, full screen and picture in picture. SwiftUI's
/// `VideoPlayer` can crash while loading unless something else has loaded AVKit first. The server's conversions use it too
/// (ServerConvertedPlayer.swift).
struct PlayerSurface: NSViewRepresentable {
  let player: AVPlayer

  func makeNSView(context: Context) -> AVPlayerView {
    let view = AVPlayerView()
    view.controlsStyle = .floating
    view.showsFullScreenToggleButton = true
    view.allowsPictureInPicturePlayback = true
    view.player = player
    return view
  }

  func updateNSView(_ view: AVPlayerView, context: Context) {
    if view.player !== player { view.player = player }
  }

  static func dismantleNSView(_ view: AVPlayerView, coordinator: ()) { view.player = nil }
}

struct PlayerView: View {
  let request: StreamRequest
  @Environment(TorrentStore.self) private var store
  @Environment(MediaStore.self) private var media
  @Environment(CloudStore.self) private var cloud
  @Environment(\.dismiss) private var dismiss

  /// Whether it's still in the app. A file that's open could be played on after it was deleted.
  private var isListed: Bool {
    if let location = request.cloud { return cloud.account(location.account) != nil }
    if let id = request.mediaID { return media.items.contains { $0.id == id } }
    return store.torrents.contains { $0.id.rawValue == request.torrentID }
  }

  var body: some View {
    // Its window closes with it, and that stops it.
    player.onChange(of: isListed) { wasListed, isListed in if wasListed, !isListed { dismiss() } }
  }

  @ViewBuilder private var player: some View {
    if let location = request.cloud {
      CloudPlayerView(location: location, size: request.size, name: request.name)
    } else if let id = request.mediaID { MediaPlayerView(id: id, name: request.name) } else { StreamPlayerView(request: request) }
  }
}

/// Plays a web download straight from the site while the file arrives separately, so playback starts
/// right away and skipping ahead only has to buffer from there.
struct MediaPlayerView: View {
  @Environment(MediaStore.self) private var media
  let id: String
  let name: String
  @State private var player: AVPlayer?
  @State private var address: URL?
  @State private var problem: String?
  @State private var isBuffering = true
  /// What a paired server converts it to, for one of its videos (ServerConvertedPlayer.swift).
  @State private var conversion: ServerConversion?
  @State private var converting: ServerConvertedPlayer?
  @State private var asksServer = false
  @State private var attempt = 0

  private var item: MediaItem? { media.items.first { $0.id == id } }

  var body: some View {
    ZStack {
      Color.black.ignoresSafeArea()
      if let player {
        PlayerSurface(player: player)
          .ignoresSafeArea()
        if item?.options.kind == .audio {
          Image(systemName: "music.note")
            .font(.system(size: 64))
            .foregroundStyle(.white.opacity(0.5))
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
      }
      if let problem {
        ContentUnavailableView("Can’t Play Yet", systemImage: "play.rectangle", description: Text(problem))
          .foregroundStyle(.white)
      } else if isBuffering {
        ProgressView()
          .controlSize(.large)
          .padding(20)
          .glassEffect(.regular, in: .rect(cornerRadius: 18))
          .accessibilityLabel("Buffering…")
      }
    }
    .navigationTitle(name)
    .navigationSubtitle(item.map { $0.state == .finished ? "" : MediaStatus.describe($0) } ?? "")
    .modifier(
      ServerConverting(
        conversion: conversion, converting: $converting, isAsking: asksServer, handOver: handOver,
        original: {
          asksServer = false
          attempt += 1
        }))
    .task(id: attempt) { await play() }
    .task {
      while !Task.isCancelled {
        isBuffering = player?.timeControlStatus != .playing && player?.timeControlStatus != .paused
        try? await Task.sleep(for: .milliseconds(300))
      }
    }
    .onDisappear {
      player?.pause()
      player?.replaceCurrentItem(with: nil)
      player = nil
      if let address { media.stopStream(address) }
      converting?.stop()
    }
  }

  /// The server's conversion takes over from the file as it is.
  private func handOver() -> Double {
    let position = player?.currentTime().seconds ?? 0
    player?.pause()
    player?.replaceCurrentItem(with: nil)
    player = nil
    asksServer = false
    if let address { media.stopStream(address) }
    address = nil
    return position.isFinite ? position : 0
  }

  private func play() async {
    if let mirror = media.server {
      if conversion == nil { conversion = .media(id, isAudio: item?.options.kind == .audio) }
      await conversion?.ask(mirror)
    }
    // An address from an earlier lookup may have expired, so the second try asks for a new one.
    for isRetry in [false, true] {
      do {
        let address = try await media.stream(for: id)
        self.address = address
        let asset = try await PlayerAsset.make(for: address)
        guard try await asset.load(.isPlayable) else {
          // A paired server's video that it can convert (ServerMirror+Converting.swift).
          if conversion?.canConvert == true {
            asksServer = true
            return
          }
          throw MediaError.notStreamable
        }
        let player = AVPlayer(playerItem: AVPlayerItem(asset: asset))
        self.player = player
        player.play()
        return
      } catch let error as MediaError {
        problem = error.message
        return
      } catch let error as RouteError {
        // The privacy settings don't let it play from the web now, and another address wouldn't either.
        problem = error.localizedDescription
        return
      } catch {
        media.forgetStream(for: id)
        if isRetry {
          problem = error.localizedDescription
        } else if let address {
          // The first one is let go of before the next, also on a server.
          media.stopStream(address)
          self.address = nil
        }
      }
    }
  }
}

/// Plays a file from cloud storage, fetching only the part that's being played and a little ahead.
struct CloudPlayerView: View {
  @Environment(CloudStore.self) private var cloud
  @Environment(MediaStore.self) private var media
  let location: CloudLocation
  let size: Int64?
  let name: String
  @State private var player: AVPlayer?
  @State private var address: URL?
  /// The store that serves `address`: this Mac's, or a server's copy, which the window's environment no longer has once this Mac
  /// or another server is shown.
  @State private var playbackCloud: CloudStore?
  @State private var problem: String?
  /// It arrives fine, but macOS doesn't know the format.
  @State private var needsOtherApp = false
  @State private var wrapped = WrappedMedia()
  @State private var isBuffering = true
  @State private var attempt = 0
  /// What a paired server converts it to, for a file of one of its connections (ServerConvertedPlayer.swift).
  @State private var conversion: ServerConversion?
  @State private var converting: ServerConvertedPlayer?
  @State private var asksServer = false

  var body: some View {
    ZStack {
      Color.black.ignoresSafeArea()
      if let player { PlayerSurface(player: player).ignoresSafeArea() }
      if wrapped.isAsking, problem == nil {
        ConversionQuestion(convert: {
          wrapped.allowConversion()
          attempt += 1
        }, playElsewhere: openInOtherApp)
      } else if needsOtherApp {
        ContentUnavailableView {
          Label("Can’t Play This Format", systemImage: "play.rectangle")
        } description: {
          Text("macOS can’t play this kind of file, but apps such as IINA and VLC can. They also only fetch what they play. Keep this window open meanwhile.")
        } actions: {
          Button("Play in Another App…", action: openInOtherApp)
        }
        .foregroundStyle(.white)
      } else if let problem {
        ContentUnavailableView {
          Label("Playback Stopped", systemImage: "exclamationmark.icloud")
        } description: {
          Text(problem)
        } actions: {
          Button("Try Again") { attempt += 1 }
        }
        .foregroundStyle(.white)
      } else if isBuffering {
        ProgressView()
          .controlSize(.large)
          .padding(20)
          .glassEffect(.regular, in: .rect(cornerRadius: 18))
          .accessibilityLabel("Buffering…")
      }
    }
    .navigationTitle(name)
    .navigationSubtitle(cloud.account(location.account)?.name ?? "")
    .modifier(
      ServerConverting(
        conversion: conversion, converting: $converting, isAsking: asksServer, handOver: handOver,
        original: {
          asksServer = false
          attempt += 1
        }, playElsewhere: openInOtherApp))
    .task(id: attempt) { await play() }
    .task {
      while !Task.isCancelled {
        try? await Task.sleep(for: .milliseconds(300))
        guard let player else { continue }
        isBuffering = player.timeControlStatus == .waitingToPlayAtSpecifiedRate
        if problem == nil, let address, let reason = await cloud.playback.problem(at: address), isBuffering || player.currentItem?.status == .failed {
          problem = reason.localizedDescription
          player.pause()
        }
      }
    }
    .onDisappear {
      player?.pause()
      player?.replaceCurrentItem(with: nil)
      player = nil
      let serving = playbackCloud ?? cloud
      Task {
        await wrapped.stop()
        if let address { await serving.playback.stop(address) }
      }
      converting?.stop()
    }
  }

  /// The server's conversion takes over from the file as it is.
  private func handOver() -> Double {
    let position = player?.currentTime().seconds ?? 0
    player?.pause()
    player?.replaceCurrentItem(with: nil)
    player = nil
    asksServer = false
    if let address {
      let serving = playbackCloud ?? cloud
      Task { await serving.playback.stop(address) }
    }
    address = nil
    return position.isFinite ? position : 0
  }

  private func play() async {
    let position = player?.currentTime()
    problem = nil
    needsOtherApp = false
    isBuffering = true
    if let mirror = cloud.server {
      if conversion == nil { conversion = .cloud(location) }
      await conversion?.ask(mirror)
    }
    do {
      await cloud.load()
      guard let drive = cloud.drive(location.account) else { throw CloudError.connectionRemoved }
      var size = size
      if size == nil { size = try await drive.list(CloudPath.parent(location.path)).first { $0.path == location.path }?.size }
      if let address { await (playbackCloud ?? cloud).playback.stop(address) }
      let address = try await cloud.playback.address(for: CloudItem(path: location.path, isFolder: false, size: size), on: drive)
      self.address = address
      playbackCloud = cloud
      var asset: AVURLAsset? = try await PlayerAsset.make(for: address)
      if (try? await asset?.load(.isPlayable)) != true {
        if let reason = await cloud.playback.problem(at: address) { throw reason }
        // A paired server's file, which it can convert there, so that less comes through the line (ServerMirror+Converting.swift).
        if conversion?.canConvert == true {
          asksServer = true
          return
        }
        do { asset = try await wrapped.asset(for: address, from: media) } catch {
          try Task.checkCancellation()
          asset = nil
          needsOtherApp = true
        }
        if asset == nil, let reason = await cloud.playback.problem(at: address) { throw reason }
      }
      guard let asset else { return }
      let item = AVPlayerItem(asset: asset)
      item.preferredForwardBufferDuration = 30
      let player = AVPlayer(playerItem: item)
      if let position, position.isNumeric { await player.seek(to: position) }
      self.player = player
      player.play()
    } catch is CancellationError {
    } catch {
      problem = error.localizedDescription
    }
  }

  private func openInOtherApp() {
    guard let address else { return }
    let panel = NSOpenPanel()
    panel.directoryURL = URL(filePath: "/Applications")
    panel.allowedContentTypes = [.application]
    panel.prompt = String(localized: "Open")
    guard panel.runModal() == .OK, let app = panel.url else { return }
    NSWorkspace.shared.open([address], withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration())
  }
}

/// Plays a file while it downloads. The engine's local stream server prioritizes the pieces
/// under the playhead; seeking moves that window.
struct StreamPlayerView: View {
  @Environment(TorrentStore.self) private var store
  @Environment(MediaStore.self) private var media
  let request: StreamRequest

  @State private var player: AVPlayer?
  @State private var buffered: Int64 = 0
  @State private var isPlayable = true
  @State private var isBuffering = true
  @State private var streamURL: URL?
  /// Why a server's file can't be read now.
  @State private var problem: String?
  /// Where this Mac reads a server's file through the connection, which ends with the window.
  @State private var serverAddress: URL?
  @State private var wrapped = WrappedMedia()
  @State private var attempt = 0
  /// What a paired server converts it to, for one of its files (ServerConvertedPlayer.swift).
  @State private var conversion: ServerConversion?
  @State private var converting: ServerConvertedPlayer?
  @State private var asksServer = false

  private var id: TorrentID { TorrentID(rawValue: request.torrentID) }

  var body: some View {
    ZStack {
      Color.black.ignoresSafeArea()
      if let player, isPlayable {
        PlayerSurface(player: player)
          .ignoresSafeArea()
      } else if wrapped.isAsking {
        ConversionQuestion(convert: {
          wrapped.allowConversion()
          attempt += 1
        })
      } else if let problem {
        ContentUnavailableView {
          Label("Playback Stopped", systemImage: "exclamationmark.icloud")
        } description: {
          Text(problem)
        } actions: {
          Button("Try Again") { attempt += 1 }
        }
        .foregroundStyle(.white)
      } else if !isPlayable {
        ContentUnavailableView {
          Label("Can’t Play This Format", systemImage: "play.rectangle")
        } description: {
          Text("“\(request.name)” uses a format macOS can’t stream. You can open it in another app once it finishes downloading.")
        } actions: {
          if let streamURL {
            Button("Copy Stream Address") {
              NSPasteboard.general.clearContents()
              NSPasteboard.general.setString(streamURL.absoluteString, forType: .string)
            }
          }
        }
        .foregroundStyle(.white)
      }
      if isBuffering, isPlayable, !wrapped.isAsking, problem == nil {
        VStack(spacing: 10) {
          ProgressView()
          Text("Buffering… \(Format.bytes(buffered)) ready")
            .font(.callout)
            .monospacedDigit()
        }
        .padding(20)
        .glassEffect(.regular, in: .rect(cornerRadius: 18))
        .accessibilityElement(children: .combine)
      }
    }
    .navigationTitle(request.name)
    .modifier(
      ServerConverting(
        conversion: conversion, converting: $converting, isAsking: asksServer, handOver: handOver,
        original: {
          asksServer = false
          attempt += 1
        }))
    .task(id: attempt) { await prepare() }
    .task {
      // Buffering feedback, sampled while the window is open.
      while !Task.isCancelled {
        // A server's file is read through the connection, which this Mac's engine knows nothing of.
        if store.remote == nil { buffered = await store.session.bufferedBytes(for: id, file: request.fileIndex, from: 0) }
        isBuffering = (player?.timeControlStatus ?? .waitingToPlayAtSpecifiedRate) == .waitingToPlayAtSpecifiedRate
        try? await Task.sleep(for: .milliseconds(500))
      }
    }
    .onDisappear {
      player?.pause()
      player?.replaceCurrentItem(with: nil)
      player = nil
      if let serverAddress { store.servers?.mirror?.stopPlaying(serverAddress) }
      Task { await wrapped.stop() }
      converting?.stop()
    }
  }

  /// The server's conversion takes over from the file as it is.
  private func handOver() -> Double {
    let position = player?.currentTime().seconds ?? 0
    player?.pause()
    player?.replaceCurrentItem(with: nil)
    player = nil
    asksServer = false
    if let serverAddress { store.servers?.mirror?.stopPlaying(serverAddress) }
    serverAddress = nil
    return position.isFinite ? position : 0
  }

  private func prepare() async {
    problem = nil
    if let remote = store.remote {
      // The server's file, read through the connection (ServerMirror.swift).
      do {
        guard let mirror = store.servers?.mirror, mirror.link === remote else { throw ServerLinkError.notYet }
        if let serverAddress { mirror.stopPlaying(serverAddress) }
        serverAddress = nil
        let size = await store.details(for: id)?.files.first { $0.index == request.fileIndex }?.length
        if conversion == nil { conversion = .torrent(id, file: request.fileIndex) }
        await conversion?.ask(mirror)
        let url = try await mirror.playTorrent(id, file: request.fileIndex, size: size)
        // The window may have closed meanwhile, and then nobody reads it.
        guard !Task.isCancelled else { return mirror.stopPlaying(url) }
        serverAddress = url
        return await open(url)
      } catch {
        if !Task.isCancelled { problem = error.localizedDescription }
        return
      }
    }
    await store.session.prioritizeForPlayback(id, file: request.fileIndex, offset: 0)
    guard let url = await store.session.streamURL(for: id, file: request.fileIndex) else { return }
    await open(url)
  }

  private func open(_ url: URL) async {
    streamURL = url
    var asset = try? await PlayerAsset.make(for: url)
    if (try? await asset?.load(.isPlayable)) != true {
      // A paired server that converts does it there, so that less comes through the line (ServerMirror+Converting.swift).
      if store.remote != nil, conversion?.canConvert == true {
        asksServer = true
        return
      }
      do { asset = try await wrapped.asset(for: url, from: media) } catch {
        if !Task.isCancelled { isPlayable = false }
        return
      }
    }
    guard let asset else { return }
    let item = AVPlayerItem(asset: asset)
    item.preferredForwardBufferDuration = 20
    let player = AVPlayer(playerItem: item)
    player.automaticallyWaitsToMinimizeStalling = true
    self.player = player
    player.play()
  }
}
