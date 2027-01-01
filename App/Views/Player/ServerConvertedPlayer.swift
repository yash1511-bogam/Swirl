import AVKit
import MediaKit
import SwiftUI

/// Plays a paired server's file on this Mac as the server converts it (ServerMirror+Converting.swift): a playlist that grows from
/// where in the film it began. The film's own time is shown, and seeking outside what's converted so far starts the server again
/// there.
@Observable
@MainActor
final class ServerConvertedPlayer {
  let conversion: ServerConversion
  private(set) var player: AVPlayer?
  private(set) var problem: String?
  /// Where in the film it plays, and how far what's converted reaches, in the film's seconds.
  private(set) var time: Double = 0
  private(set) var reach: Double = 0
  /// Whether the player waits for more of the film, which the spinner shows. The player says when that changes.
  private(set) var isWaiting = false
  @ObservationIgnored private var observer: Any?
  @ObservationIgnored private var statusWatch: NSKeyValueObservation?
  @ObservationIgnored private var lastRestart: Date?
  /// Goes up with every start, so that one that was overtaken shows nothing.
  @ObservationIgnored private var generation = 0

  init(_ conversion: ServerConversion) { self.conversion = conversion }

  func start(_ quality: ServerQuality, from film: Double) async {
    letGoOfPlayer()
    generation += 1
    let mine = generation
    problem = nil
    time = film
    do {
      let made = try await conversion.play(quality, from: film)
      let asset = try await PlayerAsset.make(for: made.address)
      guard try await asset.load(.isPlayable) else { throw MediaError.notStreamable }
      guard mine == generation else { return }
      let item = AVPlayerItem(asset: asset)
      item.preferredForwardBufferDuration = 20
      let player = AVPlayer(playerItem: item)
      player.automaticallyWaitsToMinimizeStalling = true
      observer = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 2), queue: .main) { [weak self] now in
        MainActor.assumeIsolated { self?.tick(now) }
      }
      // Nothing else tells SwiftUI when the player starts or stops waiting.
      statusWatch = player.observe(\.timeControlStatus, options: [.initial]) { [weak self] _, _ in
        Task { @MainActor in self?.noteStatus() }
      }
      self.player = player
      player.play()
    } catch is CancellationError {
    } catch {
      guard mine == generation else { return }
      problem = (error as? MediaError)?.message ?? error.localizedDescription
    }
  }

  /// A point of the film: the player goes there by itself in what's converted, and the server starts again elsewhere.
  func seek(to film: Double) {
    guard let playing = conversion.playing else { return }
    let target = max(film, 0)
    if let player, conversion.reaches(target, converted: reach - playing.start) {
      time = target
      player.seek(to: CMTime(seconds: target - playing.start, preferredTimescale: 600))
    } else {
      Task { await start(playing.quality, from: target) }
    }
  }

  /// The player closed, or the file plays as it is again.
  func stop() {
    generation += 1
    letGoOfPlayer()
    conversion.stop()
  }

  private func tick(_ now: CMTime) {
    guard let playing = conversion.playing, let item = player?.currentItem else { return }
    let own = now.seconds.isFinite ? max(now.seconds, 0) : 0
    time = playing.start + own
    let made = item.seekableTimeRanges.map(\.timeRangeValue).last?.end.seconds ?? 0
    reach = playing.start + (made.isFinite ? max(made, 0) : 0)
    guard item.status == .failed else { return }
    // Such as a part that the server let go of after seeking far back: it converts again from here, once.
    let reason = item.error?.localizedDescription
    letGoOfPlayer()
    if let lastRestart, Date().timeIntervalSince(lastRestart) < 15 {
      problem = reason ?? String(localized: "The server couldn’t convert this file.")
      return
    }
    lastRestart = Date()
    let from = time
    Task { await start(playing.quality, from: from) }
  }

  private func noteStatus() { isWaiting = player?.timeControlStatus == .waitingToPlayAtSpecifiedRate }

  private func letGoOfPlayer() {
    if let observer { player?.removeTimeObserver(observer) }
    observer = nil
    statusWatch?.invalidate()
    statusWatch = nil
    isWaiting = false
    player?.pause()
    player?.replaceCurrentItem(with: nil)
    player = nil
  }
}

/// What a Mac player of a paired server's file adds for the server's conversions: the question where this Mac can't play it as
/// it is, the quality menu for a slow line, and the converted picture with the film's position.
struct ServerConverting: ViewModifier {
  let conversion: ServerConversion?
  @Binding var converting: ServerConvertedPlayer?
  /// This Mac can't play the file as it is.
  let isAsking: Bool
  /// Stops the file as it is, and says where in it it was.
  let handOver: () -> Double
  /// Plays the file as it is again.
  let original: () -> Void
  var playElsewhere: (() -> Void)?

  func body(content: Content) -> some View {
    content
      .overlay {
        if let converting {
          ZStack {
            Color.black.ignoresSafeArea()
            if let player = converting.player { PlayerSurface(player: player).ignoresSafeArea() }
            if let problem = converting.problem {
              ContentUnavailableView {
                Label("Playback Stopped", systemImage: "exclamationmark.icloud")
              } description: {
                Text(problem)
              } actions: {
                Button("Try Again") { if let quality = converting.conversion.choice { choose(quality) } }
              }
              .foregroundStyle(.white)
            } else if converting.conversion.isStarting || converting.isWaiting {
              VStack(spacing: 10) {
                ProgressView()
                if converting.conversion.isStarting { Text("Converting…").font(.callout) }
              }
              .padding(20)
              .glassEffect(.regular, in: .rect(cornerRadius: 18))
              .accessibilityElement(children: .combine)
            }
            ServerConvertedBar(player: converting)
          }
        } else if isAsking, let conversion, conversion.canConvert {
          ZStack {
            Color.black.ignoresSafeArea()
            ServerConversionQuestion(conversion: conversion, convert: { choose($0) }, playElsewhere: playElsewhere)
          }
        }
      }
      .toolbar {
        if let conversion, conversion.canConvert {
          ToolbarItem {
            Menu {
              Picker("Quality", selection: Binding(get: { converting?.conversion.playing?.quality }, set: { choose($0) })) {
                Text("Original").tag(ServerQuality?.none)
                ForEach(conversion.qualities) { Text($0.title).tag(Optional($0)) }
              }
              .pickerStyle(.inline)
            } label: {
              Label("Quality", systemImage: "dial.medium")
            }
            .help("Quality")
          }
        }
      }
  }

  /// A quality from the server, from where it plays now, or the file as it is with nil.
  private func choose(_ quality: ServerQuality?) {
    guard let conversion else { return }
    guard let quality else {
      converting?.stop()
      converting = nil
      return original()
    }
    let from = converting?.time ?? handOver()
    let player = converting ?? ServerConvertedPlayer(conversion)
    converting = player
    Task { await player.start(quality, from: from) }
  }
}

/// Asks before the server converts a file that this Mac can't play as it is.
struct ServerConversionQuestion: View {
  @Bindable var conversion: ServerConversion
  let convert: (ServerQuality) -> Void
  var playElsewhere: (() -> Void)?

  var body: some View {
    ContentUnavailableView {
      Label("Convert While Playing?", systemImage: "arrow.trianglehead.2.clockwise.rotate.90")
    } description: {
      Text("Macs can’t play this format as it is. The server can convert it while you watch or listen, in the quality you choose.")
    } actions: {
      Picker("Quality", selection: $conversion.choice) {
        ForEach(conversion.qualities) { Text($0.title).tag(Optional($0)) }
      }
      .pickerStyle(.menu)
      .fixedSize()
      Button("Convert and Play") { if let choice = conversion.choice { convert(choice) } }
        .keyboardShortcut(.defaultAction)
        .disabled(conversion.choice == nil || conversion.isStarting)
      if let playElsewhere { Button("Play in Another App…", action: playElsewhere) }
    }
    .foregroundStyle(.white)
  }
}

/// The film's position while the server converts it: its whole length where the server knows it, and a minute back or ahead,
/// which starts the server again where nothing is converted yet.
struct ServerConvertedBar: View {
  let player: ServerConvertedPlayer
  @State private var scrubbing: Double?

  var body: some View {
    if let playing = player.conversion.playing {
      HStack(spacing: 12) {
        Button("Back 1 Minute", systemImage: "gobackward.60") { player.seek(to: player.time - 60) }
          .labelStyle(.iconOnly)
        Text(MediaFormat.duration(scrubbing ?? player.time)).monospacedDigit()
        if let length = playing.length {
          Slider(
            value: Binding(get: { min(scrubbing ?? player.time, length) }, set: { scrubbing = $0 }), in: 0...max(length, 1),
            onEditingChanged: { isEditing in
              guard !isEditing, let target = scrubbing else { return }
              scrubbing = nil
              player.seek(to: target)
            })
          .frame(minWidth: 160)
          .accessibilityLabel("Position in the Film")
          .accessibilityValue(Text(verbatim: MediaFormat.duration(player.time) + " / " + MediaFormat.duration(length)))
          Text(MediaFormat.duration(length)).monospacedDigit()
        }
        Button("Forward 1 Minute", systemImage: "goforward.60") { player.seek(to: player.time + 60) }
          .labelStyle(.iconOnly)
        Text(playing.quality.title).foregroundStyle(.secondary)
      }
      .buttonStyle(.borderless)
      .font(.callout)
      .padding(.horizontal, 14)
      .padding(.vertical, 8)
      .glassEffect(.regular, in: .capsule)
      .frame(maxWidth: 620)
      .padding(.top, 12)
      .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }
  }
}
