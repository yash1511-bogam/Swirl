import AVFoundation
import SwiftUI

/// Something playing, full screen. Drag sideways to move through it, up and down at the edges for brightness
/// and volume, down the middle to put it away. Tap twice to skip, pinch to fill.
struct PlayerScreen: View {
  @Environment(AppModel.self) private var app
  @Environment(PhoneSettings.self) private var phone
  @Environment(\.dismiss) private var dismiss
  let request: StreamRequest

  @State private var model: PlayerModel?
  @State private var pip = PictureInPicture()
  @State private var showsControls = true
  @State private var hiding: Task<Void, Never>?
  @State private var fills = false
  @State private var pinch: CGFloat = 1
  @State private var size: CGSize = .zero
  @State private var drag: Drag?
  @State private var pull: CGFloat = 0
  @State private var skips: Skips?
  @State private var willFill: Bool?
  @State private var isLeaving = false
  @State private var notch: Int?

  private enum Drag: Equatable {
    case seek(from: Double)
    case brightness(from: CGFloat)
    case volume(from: Float)
    case leave
  }

  private struct Skips: Equatable {
    var forward: Bool
    var seconds: Int
    var id = UUID()
  }

  var body: some View {
    let away = min(max(pull / 400, 0), 1)
    ZStack {
      Color.black.opacity(1 - away * 0.7).ignoresSafeArea()
      Group {
        if let model {
          content(model)
          gestures(model)
          if let skips { skipHint(skips) }
          if let drag { level(drag) }
          if showsControls, model.trouble == nil { controls(model).transition(.opacity) }
          if let trouble = model.trouble { troubleView(trouble, model) }
        }
      }
      // The whole thing comes along with the finger, and gets smaller like something moving away.
      .scaleEffect(Motion.isReduced ? 1 : 1 - away * 0.25)
      .offset(y: pull)
      .clipShape(.rect(cornerRadius: pull > 0 ? 36 : 0, style: .continuous))
    }
    .background { SystemVolume().frame(width: 1, height: 1).opacity(0.01).accessibilityHidden(true) }
    .presentationBackground(.clear)
    .environment(\.colorScheme, .dark)
    .statusBarHidden(!showsControls)
    .persistentSystemOverlays(showsControls ? .automatic : .hidden)
    .onGeometryChange(for: CGSize.self) { $0.size } action: { size = $0 }
    .task {
      let model = PlayerModel(request, app: app)
      self.model = model
      UIApplication.shared.isIdleTimerDisabled = phone.keepsScreenOn
      await model.open()
      hideSoon()
    }
    .onDisappear {
      UIApplication.shared.isIdleTimerDisabled = false
      model?.close()
    }
  }

  // MARK: Picture

  @ViewBuilder private func content(_ model: PlayerModel) -> some View {
    if let player = model.player {
      PlayerSurface(player: player, fills: fills, pip: pip).scaleEffect(pinch).ignoresSafeArea()
      if model.isAudio {
        VStack(spacing: 24) {
          FillingAppIcon(progress: model.duration > 0 ? model.time / model.duration : 0, size: 180).shadow(color: .black.opacity(0.5), radius: 30, y: 16)
          Text(request.name).font(.title3.weight(.semibold)).foregroundStyle(.white).multilineTextAlignment(.center).padding(.horizontal, 40)
        }
        .allowsHitTesting(false)
      }
    }
    if model.isBuffering, model.trouble == nil, drag == nil {
      VStack(spacing: 8) {
        // With the controls showing, the middle one turns instead.
        ProgressView().controlSize(.large).tint(.white).opacity(showsControls ? 0 : 1).padding(.bottom, showsControls ? 72 : 0)
        if case .torrent = request.source {
          Text("Buffering… \(Format.bytes(model.buffered)) ready").font(.callout).monospacedDigit().foregroundStyle(.white.opacity(0.8))
        }
      }
      .allowsHitTesting(false)
    }
  }

  // MARK: Gestures

  private func gestures(_ model: PlayerModel) -> some View {
    Color.clear
      .contentShape(.rect)
      .ignoresSafeArea()
      .gesture(
        SpatialTapGesture(count: 2).onEnded { tap in doubleTap(at: tap.location, model) }
          .exclusively(before: TapGesture().onEnded { toggleControls() }))
      .simultaneousGesture(
        DragGesture(minimumDistance: 14)
          .onChanged { move($0, model) }
          .onEnded { finish($0, model) })
      .simultaneousGesture(
        MagnifyGesture()
          .onChanged { value in
            pinch = 1 + Motion.rubber(value.magnification - 1, limit: 0.5)
            feel(fill: value.magnification > 1)
          }
          .onEnded { value in
            let fill = value.magnification > 1
            willFill = nil
            withAnimation(Motion.considerate(Motion.regular)) {
              fills = fill
              pinch = 1
            }
          })
      .accessibilityLabel(request.name)
      .accessibilityAddTraits(.isButton)
      .accessibilityAction { toggleControls() }
      .accessibilityAction(.escape) { dismiss() }
  }

  /// Clicks when letting go would change how the picture fits, and again when it no longer would.
  private func feel(fill: Bool) {
    guard fill != willFill ?? fills else { return }
    Haptics.play(fill == fills ? .disarm : .arm)
    willFill = fill
  }

  private func doubleTap(at point: CGPoint, _ model: PlayerModel) {
    let third = size.width / 3
    guard point.x < third || point.x > third * 2 else { return model.togglePlaying() }
    let forward = point.x > size.width / 2
    Haptics.play(.tick)
    model.skip(forward ? 10 : -10)
    // Tapping on adds up, as fast as the thumb likes.
    let seconds = skips?.forward == forward ? (skips?.seconds ?? 0) + 10 : 10
    let new = Skips(forward: forward, seconds: seconds)
    withAnimation(Motion.considerate(Motion.light)) { skips = new }
    Task {
      try? await Task.sleep(for: .milliseconds(800))
      if skips == new { withAnimation(.easeOut(duration: 0.2)) { skips = nil } }
    }
  }

  private func move(_ value: DragGesture.Value, _ model: PlayerModel) {
    if drag == nil {
      if abs(value.translation.width) > abs(value.translation.height) {
        drag = .seek(from: model.time)
      } else if value.startLocation.x < size.width * 0.22 {
        drag = .brightness(from: screen?.brightness ?? 0.5)
      } else if value.startLocation.x > size.width * 0.78 {
        drag = .volume(from: SystemVolume.value)
      } else {
        drag = .leave
      }
      Haptics.prepare()
    }
    switch drag {
    case .seek(let start):
      // A full width is two minutes, or the whole thing if it's shorter. Slower higher up, like the system's.
      let span = min(model.duration, 120)
      let target = min(max(start + value.translation.width / max(size.width, 1) * span, 0), model.duration)
      if Int(target / 5) != Int((model.scrubbing ?? start) / 5) { Haptics.play(.tick) }
      model.scrubbing = target
    case .brightness(let start):
      screen?.brightness = min(max(start - value.translation.height / (size.height * 0.7), 0), 1)
      step(to: Double(screen?.brightness ?? 0))
    case .volume(let start):
      SystemVolume.value = min(max(start - Float(value.translation.height / (size.height * 0.7)), 0), 1)
      step(to: Double(start) - value.translation.height / (size.height * 0.7))
    case .leave:
      pull = value.translation.height > 0 ? value.translation.height : Motion.rubber(value.translation.height, limit: 60)
      let isFar = pull > size.height * 0.35
      if isFar != isLeaving {
        isLeaving = isFar
        Haptics.play(isFar ? .arm : .disarm)
      }
    case nil: break
    }
  }

  /// Brightness and volume have ten notches.
  private func step(to level: Double) {
    let new = Int(min(max(level, 0), 1) * 10)
    if let notch, notch != new { Haptics.play(.tick) }
    notch = new
  }

  private func finish(_ value: DragGesture.Value, _ model: PlayerModel) {
    switch drag {
    case .seek:
      if let target = model.scrubbing { model.seek(to: target) }
      model.scrubbing = nil
    case .leave:
      if Motion.landing(from: pull, velocity: value.velocity.height) > size.height * 0.35 {
        withAnimation(Motion.release(velocity: value.velocity.height, distance: size.height - pull, bounce: 0)) { pull = size.height }
        Task {
          try? await Task.sleep(for: .milliseconds(220))
          var still = Transaction()
          still.disablesAnimations = true
          withTransaction(still) { dismiss() }
        }
      } else {
        withAnimation(Motion.release(velocity: value.velocity.height, distance: -pull)) { pull = 0 }
      }
    default: break
    }
    drag = nil
    notch = nil
    isLeaving = false
    hideSoon()
  }

  private var screen: UIScreen? { UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.screen }.first }

  // MARK: What the finger does

  private func skipHint(_ skips: Skips) -> some View {
    HStack {
      if skips.forward { Spacer() }
      VStack(spacing: 8) {
        Image(systemName: skips.forward ? "forward.fill" : "backward.fill").font(.title).symbolEffect(.bounce, value: skips.seconds)
        Text("\(skips.seconds) seconds").font(.subheadline.weight(.semibold)).monospacedDigit().contentTransition(.numericText())
      }
      .foregroundStyle(.white)
      .frame(width: size.width * 0.38)
      .frame(maxHeight: .infinity)
      .background {
        Ellipse().fill(.white.opacity(0.13)).scaleEffect(x: 1.5, y: 1.3).offset(x: size.width * (skips.forward ? 0.12 : -0.12))
      }
      if !skips.forward { Spacer() }
    }
    .ignoresSafeArea()
    .allowsHitTesting(false)
    .transition(.opacity)
  }

  @ViewBuilder private func level(_ drag: Drag) -> some View {
    switch drag {
    case .brightness: LevelBar(value: Double(screen?.brightness ?? 0), symbol: "sun.max.fill", tick: pull)
    case .volume: LevelBar(value: Double(SystemVolume.value), symbol: "speaker.wave.2.fill", tick: pull)
    case .seek:
      if let model, let target = model.scrubbing {
        VStack(spacing: 4) {
          Text(MediaFormat.duration(target)).font(.system(size: 46, weight: .bold, design: .rounded)).monospacedDigit()
          Text((target >= model.time ? "+" : "−") + MediaFormat.duration(abs(target - model.time))).font(.headline).monospacedDigit().opacity(0.75)
        }
        .foregroundStyle(.white)
        .shadow(radius: 12)
        .allowsHitTesting(false)
      }
    case .leave: EmptyView()
    }
  }

  // MARK: Controls

  private func controls(_ model: PlayerModel) -> some View {
    ZStack {
      // Dims the picture just enough to read white on it.
      LinearGradient(colors: [.black.opacity(0.5), .clear, .clear, .black.opacity(0.55)], startPoint: .top, endPoint: .bottom)
        .ignoresSafeArea()
        .allowsHitTesting(false)
      VStack {
        HStack(spacing: 8) {
          glassButton("Close", "chevron.down") { dismiss() }
          Text(request.name).font(.headline).lineLimit(1).truncationMode(.middle).foregroundStyle(.white).frame(maxWidth: .infinity)
          if !model.isAudio, pip.isPossible { glassButton("Picture in Picture", "pip.enter") { pip.toggle() } }
          AirPlayButton().frame(width: 44, height: 44).glassEffect(.clear.interactive(), in: .circle).accessibilityLabel("AirPlay")
          options(model)
        }
        Spacer()
        HStack(spacing: 32) {
          glassButton("Back 10 Seconds", "gobackward.10", size: 58) { model.skip(-10) }
          if model.isBuffering {
            ProgressView().controlSize(.large).tint(.white).frame(width: 78, height: 78).glassEffect(.clear, in: .circle).accessibilityLabel("Buffering…")
          } else {
            glassButton(model.isPlaying ? "Pause" : "Play", model.isPlaying ? "pause.fill" : "play.fill", size: 78) { model.togglePlaying() }
          }
          glassButton("Forward 10 Seconds", "goforward.10", size: 58) { model.skip(10) }
        }
        Spacer()
        Scrubber(model: model) { hideSoon() }
      }
      .padding(.horizontal, 16)
      .padding(.vertical, 12)
    }
  }

  private func glassButton(_ title: LocalizedStringKey, _ symbol: String, size: CGFloat = 44, action: @escaping () -> Void) -> some View {
    Button {
      action()
      hideSoon()
    } label: {
      Image(systemName: symbol)
        .font(.system(size: size * 0.4, weight: .semibold))
        .foregroundStyle(.white)
        .contentTransition(.symbolEffect(.replace))
        .frame(width: size, height: size)
        .contentShape(.circle)
    }
    .buttonStyle(.plain)
    .glassEffect(.clear.interactive(), in: .circle)
    .accessibilityLabel(title)
  }

  private func options(_ model: PlayerModel) -> some View {
    Menu {
      Picker("Speed", systemImage: "gauge.with.dots.needle.67percent", selection: Binding(get: { model.rate }, set: { model.rate = $0 })) {
        ForEach([0.5, 0.75, 1, 1.25, 1.5, 2] as [Float], id: \.self) { Text(verbatim: "\($0.formatted())×").tag($0) }
      }
      .pickerStyle(.menu)
      if !model.subtitles.isEmpty {
        Picker("Subtitles", systemImage: "captions.bubble", selection: Binding(get: { model.subtitle }, set: { model.choose(subtitle: $0) })) {
          Text("Off").tag(AVMediaSelectionOption?.none)
          ForEach(model.subtitles, id: \.self) { Text($0.displayName).tag(Optional($0)) }
        }
        .pickerStyle(.menu)
      }
      if model.languages.count > 1 {
        Picker("Language", systemImage: "waveform", selection: Binding(get: { model.language }, set: { model.choose(language: $0) })) {
          ForEach(model.languages, id: \.self) { Text($0.displayName).tag(Optional($0)) }
        }
        .pickerStyle(.menu)
      }
      Button(fills ? "Fit to Screen" : "Fill Screen", systemImage: fills ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right") {
        withAnimation(Motion.considerate(Motion.regular)) { fills.toggle() }
      }
      if let url = model.address, url.isFileURL { Button("Share…", systemImage: "square.and.arrow.up") { ShareSheet.present([url]) } }
    } label: {
      Image(systemName: "ellipsis").font(.system(size: 18, weight: .semibold)).foregroundStyle(.white).frame(width: 44, height: 44).contentShape(.circle)
    }
    .glassEffect(.clear.interactive(), in: .circle)
    .accessibilityLabel("More")
  }

  private func troubleView(_ trouble: PlayerModel.Trouble, _ model: PlayerModel) -> some View {
    VStack {
      HStack {
        glassButton("Close", "chevron.down") { dismiss() }
        Spacer()
      }
      .padding(.horizontal, 16)
      .padding(.top, 12)
      ContentUnavailableView {
        Label(trouble == .format ? "Can’t Play This Format" : "Playback Stopped", systemImage: trouble == .format ? "play.rectangle" : "exclamationmark.triangle")
      } description: {
        switch trouble {
        case .format: Text("iOS can’t play this kind of file, but apps such as VLC can. Share it with one of them once it’s finished.")
        case .stopped(let reason): Text(reason)
        }
      } actions: {
        if trouble == .format, let url = model.address {
          if url.isFileURL {
            Button("Open With") { OpenIn.present(url) }.buttonStyle(.borderedProminent)
          } else {
            Button("Copy Stream Address") { UIPasteboard.general.string = url.absoluteString }.buttonStyle(.borderedProminent)
          }
        } else {
          Button("Try Again") { Task { await model.open() } }.buttonStyle(.borderedProminent)
        }
      }
      .foregroundStyle(.white)
    }
  }

  private func toggleControls() {
    withAnimation(.easeInOut(duration: 0.2)) { showsControls.toggle() }
    if showsControls { hideSoon() }
  }

  private func hideSoon() {
    hiding?.cancel()
    hiding = Task {
      try? await Task.sleep(for: .seconds(3.5))
      guard !Task.isCancelled, model?.isPlaying == true, model?.scrubbing == nil, !UIAccessibility.isVoiceOverRunning else { return }
      withAnimation(.easeInOut(duration: 0.35)) { showsControls = false }
    }
  }
}

/// A line that gets thicker when it's touched. Moving the finger away from it moves through more slowly.
private struct Scrubber: View {
  let model: PlayerModel
  let onEnd: () -> Void
  @State private var width: CGFloat = 300
  @State private var last: CGFloat?
  @State private var isHeld = false

  var body: some View {
    let time = model.scrubbing ?? model.time, length = max(model.duration, 0.01)
    VStack(spacing: 8) {
      ZStack(alignment: .leading) {
        Capsule().fill(.white.opacity(0.22))
        Capsule().fill(.white.opacity(0.3)).frame(width: width * min(model.loaded / length, 1))
        Capsule().fill(.white).frame(width: max(width * min(time / length, 1), isHeld ? 16 : 8))
      }
      .frame(height: isHeld ? 16 : 8)
      .frame(height: 30)
      .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
      .contentShape(.rect.inset(by: -8))
      .gesture(
        DragGesture(minimumDistance: 0)
          .onChanged { drag in
            if last == nil {
              Haptics.prepare()
              Haptics.play(.lift)
              model.scrubbing = model.time
              withAnimation(Motion.considerate(Motion.light)) { isHeld = true }
            }
            // Half as fast for every 80 points away from the line.
            let fineness = pow(2, -max(abs(drag.translation.height) - 30, 0) / 80)
            let moved = (drag.translation.width - (last ?? 0)) / width * length * fineness
            last = drag.translation.width
            let before = model.scrubbing ?? model.time, after = min(max(before + moved, 0), length)
            model.scrubbing = after
            // Every twentieth of the whole, and both ends.
            if Int(after / length * 20) != Int(before / length * 20) { Haptics.play(.tick) }
          }
          .onEnded { _ in
            if let target = model.scrubbing { model.seek(to: target) }
            model.scrubbing = nil
            last = nil
            withAnimation(Motion.considerate(Motion.light)) { isHeld = false }
            onEnd()
          })
      HStack {
        Text(MediaFormat.duration(time))
        Spacer()
        Text("−" + MediaFormat.duration(max(model.duration - time, 0)))
      }
      .font(.footnote.weight(.medium))
      .monospacedDigit()
      .foregroundStyle(.white.opacity(0.85))
    }
    .padding(.horizontal, 4)
    .accessibilityElement(children: .ignore)
    .accessibilityLabel("Position")
    .accessibilityValue(MediaFormat.duration(time))
    .accessibilityAdjustableAction { model.skip($0 == .increment ? 10 : -10) }
  }
}

/// Brightness or volume while a finger changes it.
private struct LevelBar: View {
  let value: Double
  let symbol: String
  /// Changes with the finger, so that this is drawn again.
  let tick: CGFloat

  var body: some View {
    TimelineView(.animation) { _ in
      HStack(spacing: 12) {
        Image(systemName: symbol).foregroundStyle(.white)
        ProgressBar(value: symbol.hasPrefix("sun") ? value : Double(SystemVolume.value), tint: .white, height: 6).frame(width: 130)
      }
      .padding(.horizontal, 20)
      .frame(height: 48)
      .glassEffect(.regular, in: .capsule)
    }
    .frame(maxHeight: .infinity, alignment: .top)
    .padding(.top, 60)
    .allowsHitTesting(false)
  }
}
