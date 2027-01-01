import AVFoundation
import SwiftUI

/// Something playing, full screen. Drag sideways to move through it, up and down at the edges for brightness
/// and volume, down the middle to put it away. Tap twice to skip, pinch to fill.
struct PlayerScreen: View {
  @Environment(AppModel.self) private var app
  @Environment(PhoneSettings.self) private var phone
  @Environment(\.dismiss) private var dismiss
  @Environment(\.isUnfolded) private var isUnfolded
  let request: StreamRequest

  @State private var model: PlayerModel?
  @State private var pip = PictureInPicture()
  @State private var showsControls = true
  @State private var hiding: Task<Void, Never>?
  @State private var fills = false
  @State private var pinch: CGFloat = 1
  @State private var size: CGSize = .zero
  @State private var stage = Stage()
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
    // What's measured comes from here, and what's on top can't change it. Otherwise the buttons would move by a size that depends on them.
    Color.clear
      .onGeometryChange(for: CGSize.self) { $0.size } action: { size = $0 }
      .onGeometryChange(for: EdgeInsets.self) { $0.safeAreaInsets } action: { stage.edges = $0 }
      .background {
        Color.black.opacity(1 - away * 0.7)
          .onGeometryChange(for: Stage.Display.self) { Stage.Display($0) } action: { old, new in
            // Bending it moves things aside. Turning it is the system's to animate.
            if old.size == new.size { withAnimation(Motion.considerate(Motion.regular)) { stage.display = new } } else { stage.display = new }
          }
          .ignoresSafeArea()
      }
      .overlay {
        Group {
          if let model {
            ZStack {
              content(model)
              gestures(model)
              if let skips { skipHint(skips) }
              if let drag { level(drag).frame(maxWidth: .infinity, maxHeight: .infinity).padding(stage.hints) }
              if showsControls, model.trouble == nil { controls(model).transition(.opacity) }
              if let trouble = model.trouble { troubleView(trouble, model) }
            }
          }
        }
        // The whole thing comes along with the finger, and gets smaller like something moving away.
        .scaleEffect(Motion.isReduced ? 1 : 1 - away * 0.25)
        .offset(y: pull)
        .clipShape(Sheet(radius: pull > 0 ? 36 : 0, overhang: stage.edges))
      }
      .background { SystemVolume().frame(width: 1, height: 1).opacity(0.01).accessibilityHidden(true) }
      .presentationBackground(.clear)
      .environment(\.colorScheme, .dark)
      .statusBarHidden(!showsControls)
      .persistentSystemOverlays(showsControls ? .automatic : .hidden)
      .onChange(of: stage.isLaptop) { _, isLaptop in
        // Below the bend they're in nobody's way, so they stay.
        if isLaptop { withAnimation(.easeInOut(duration: 0.2)) { showsControls = true } }
        hideSoon()
      }
      .task {
        let model = PlayerModel(request, app: app)
        self.model = model
        app.screen.isPlaying = phone.keepsScreenOn
        await model.open()
        hideSoon()
      }
      .onChange(of: model?.isListed) { was, now in if was == true, now == false { dismiss() } }
      .onDisappear {
        // The screen may still stay on for transfers, if the person wants that.
        app.screen.isPlaying = false
        model?.close()
      }
  }

  // MARK: Picture

  @ViewBuilder private func content(_ model: PlayerModel) -> some View {
    if let player = model.player {
      PlayerSurface(player: player, fills: fills, pip: pip).scaleEffect(pinch).padding(stage.film).ignoresSafeArea()
      if model.isAudio {
        VStack(spacing: 24) {
          FillingAppIcon(progress: model.duration > 0 ? model.time / model.duration : 0, size: 180).shadow(color: .black.opacity(0.5), radius: 30, y: 16)
          Text(request.name).font(.title3.weight(.semibold)).foregroundStyle(.white).multilineTextAlignment(.center).padding(.horizontal, 40)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(stage.cover)
        .allowsHitTesting(false)
      }
    }
    if model.isBuffering, model.trouble == nil, drag == nil {
      VStack(spacing: 8) {
        // With the controls showing, the middle one turns instead.
        ProgressView().controlSize(.large).tint(.white).opacity(showsControls ? 0 : 1).padding(.bottom, showsControls ? 72 : 0)
        if model.conversion?.isStarting == true {
          Text("Converting…").font(.callout).foregroundStyle(.white.opacity(0.8))
        } else if case .torrent = request.source, model.conversion?.playing == nil {
          Text("Buffering… \(Format.bytes(model.buffered)) ready").font(.callout).monospacedDigit().foregroundStyle(.white.opacity(0.8))
        }
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity)
      .padding(stage.hints)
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
    // Taps are measured from the display's edge.
    let width = stage.display.size.width, third = width / 3
    guard point.x < third || point.x > third * 2 else { return model.togglePlaying() }
    let forward = point.x > width / 2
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

  /// How far a finger can go up or down: half of the display when it stands like a laptop.
  private var reach: CGFloat { stage.isLaptop ? size.height / 2 : size.height }

  private func move(_ value: DragGesture.Value, _ model: PlayerModel) {
    if drag == nil {
      let width = stage.display.size.width
      if abs(value.translation.width) > abs(value.translation.height) {
        drag = .seek(from: model.time)
      } else if value.startLocation.x < width * 0.22 {
        drag = .brightness(from: screen?.brightness ?? 0.5)
      } else if value.startLocation.x > width * 0.78 {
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
      screen?.brightness = min(max(start - value.translation.height / (reach * 0.7), 0), 1)
      step(to: Double(screen?.brightness ?? 0))
    case .volume(let start):
      SystemVolume.value = min(max(start - Float(value.translation.height / (reach * 0.7)), 0), 1)
      step(to: Double(start) - value.translation.height / (reach * 0.7))
    case .leave:
      pull = value.translation.height > 0 ? value.translation.height : Motion.rubber(value.translation.height, limit: 60)
      let isFar = pull > reach * 0.35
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
      if Motion.landing(from: pull, velocity: value.velocity.height) > reach * 0.35 {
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
    .padding(stage.film)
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

  /// Standing like a laptop, the middle of the lower half is the best place for them.
  private var isLow: Bool { (isUnfolded || stage.isBook) && !stage.isLaptop }
  private var small: CGFloat { isUnfolded ? 48 : Metrics.touch }

  private func controls(_ model: PlayerModel) -> some View {
    ZStack {
      // Dims the picture just enough to read white on it.
      LinearGradient(colors: [.black.opacity(0.5), .clear, .clear, .black.opacity(0.55)], startPoint: .top, endPoint: .bottom)
        .opacity(stage.isLaptop ? 0 : 1)
        .ignoresSafeArea()
        .allowsHitTesting(false)
      VStack {
        HStack(spacing: 8) {
          HStack(spacing: 8) {
            glassButton("Close", "chevron.down") { dismiss() }
            Text(request.name).font(.headline).lineLimit(1).truncationMode(.middle).foregroundStyle(.white).frame(maxWidth: .infinity)
          }
          // Of a book, the name has the first page and the buttons are at the end of the second one.
          .frame(width: stage.firstPage.map { max($0 - 16, 0) })
          if stage.isBook { Spacer(minLength: 0) }
          if !model.isAudio, pip.isPossible { glassButton("Picture in Picture", "pip.enter") { pip.toggle() } }
          AirPlayButton().frame(width: small, height: small).glassEffect(.clear.interactive(), in: .circle).accessibilityLabel("AirPlay")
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
        // Opened, they're low on the trailing side, where the thumb is, rather than in the fold.
        .frame(maxWidth: .infinity, alignment: isLow ? .trailing : .center)
        .padding(stage.side)
        if isLow { Spacer().frame(height: 8) } else { Spacer() }
        Scrubber(model: model) { hideSoon() }.padding(stage.line)
      }
      .padding(.horizontal, 16)
      .padding(.vertical, 12)
      .padding(.top, stage.below)
    }
  }

  private func glassButton(_ title: LocalizedStringKey, _ symbol: String, size: CGFloat? = nil, action: @escaping () -> Void) -> some View {
    let size = size ?? small
    return Button {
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
      if let conversion = model.conversion, conversion.canConvert {
        ServerQualityPicker(conversion: conversion) { quality in Task { await model.convert(quality) } }
      }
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
      Image(systemName: "ellipsis").font(.system(size: 18, weight: .semibold)).foregroundStyle(.white).frame(width: small, height: small).contentShape(.circle)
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
        case .format:
          if let conversion = model.conversion {
            // A file of a paired server, which the server may convert (ServerMirror+Converting.swift).
            Text(
              conversion.canConvert
                ? "iOS can’t play this format as it is. The server can convert it while you watch or listen, in the quality you choose."
                : "iOS can’t play this kind of file, and this server can’t convert it.")
          } else {
            Text("iOS can’t play this kind of file, but apps such as VLC can. Share it with one of them once it’s finished.")
          }
        case .stopped(let reason): Text(reason)
        }
      } actions: {
        if trouble == .format, let conversion = model.conversion, conversion.canConvert {
          ServerConversionChoice(conversion: conversion) { quality in Task { await model.convert(quality) } }
        } else if trouble == .format, let url = model.address {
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
      .padding(stage.side)
    }
    .padding(.top, stage.below)
  }

  private func toggleControls() {
    withAnimation(.easeInOut(duration: 0.2)) { showsControls.toggle() }
    if showsControls { hideSoon() }
  }

  private func hideSoon() {
    hiding?.cancel()
    #if DEBUG
    // For looking at them, which takes longer.
    if Demo.has("-controls") { return }
    #endif
    hiding = Task {
      try? await Task.sleep(for: .seconds(3.5))
      guard !Task.isCancelled, !stage.isLaptop, model?.isPlaying == true, model?.scrubbing == nil, !UIAccessibility.isVoiceOverRunning else { return }
      withAnimation(.easeInOut(duration: 0.35)) { showsControls = false }
    }
  }
}

/// Where things go on a display that may have the clock on one side and a bend in the middle. Half open like a book, the film stays
/// whole and what's touched moves to the second page. Standing like a laptop, the film is above the bend and the controls are below
/// it, on the half that lies firmly on the table. Everywhere else all of this is zero.
private struct Stage: Equatable {
  struct Display: Equatable, Sendable {
    var size = CGSize.zero
    var bend: CGRect?
    var hasCameraBelow = false

    init() {}
    init(_ place: GeometryProxy) { (size, bend, hasCameraBelow) = (place.size, place.bend, place.hasCameraBelow) }
  }

  var display = Display()
  /// The safe area's distance from the display's edges.
  var edges = EdgeInsets()

  var isBook: Bool { display.bend.map { $0.height > $0.width } ?? false }
  var isLaptop: Bool { display.bend.map { $0.width > $0.height } ?? false }

  /// Moves what's in the safe area's middle to the display's, where the film's is.
  private var even: EdgeInsets {
    let less = min(edges.leading, edges.trailing)
    return EdgeInsets(top: 0, leading: less - edges.leading, bottom: 0, trailing: less - edges.trailing)
  }

  /// The film's own place, from the edges of the display.
  var film: EdgeInsets {
    guard isLaptop, let bend = display.bend else { return EdgeInsets() }
    return EdgeInsets(top: edges.top, leading: 0, bottom: display.size.height - bend.minY, trailing: 0)
  }

  // These are measured from the edges of the safe area.

  /// Where buttons in the middle go.
  var side: EdgeInsets {
    var side = even
    if isBook, let bend = display.bend { side.leading = bend.maxX + 8 - edges.leading }
    return side
  }

  /// The line at the bottom is as wide as the film, unless the camera is there.
  var line: EdgeInsets { display.hasCameraBelow && !isBook ? EdgeInsets() : side }

  /// What a finger is changing, next to the buttons or on the film.
  var hints: EdgeInsets {
    var hints = side
    hints.bottom = upperHalf
    return hints
  }

  /// The picture of something that's only heard.
  var cover: EdgeInsets {
    var cover = even
    if isBook, let bend = display.bend { cover.trailing = display.size.width - bend.minX - edges.trailing }
    cover.bottom = upperHalf
    return cover
  }

  /// Where the controls begin.
  var below: CGFloat { isLaptop ? (display.bend?.maxY ?? 0) - edges.top : 0 }

  /// How wide the first page of a book is.
  var firstPage: CGFloat? { isBook ? display.bend.map { $0.minX - edges.leading } : nil }

  private var upperHalf: CGFloat { isLaptop ? display.size.height - (display.bend?.minY ?? 0) - edges.bottom : 0 }
}

/// The player as a sheet that a finger pulls away, with everything that reaches beyond the safe area.
private struct Sheet: Shape {
  var radius: CGFloat
  let overhang: EdgeInsets

  var animatableData: CGFloat {
    get { radius }
    set { radius = newValue }
  }

  func path(in rect: CGRect) -> Path {
    let whole = CGRect(
      x: rect.minX - overhang.leading, y: rect.minY - overhang.top, width: rect.width + overhang.leading + overhang.trailing,
      height: rect.height + overhang.top + overhang.bottom)
    return Path(roundedRect: whole, cornerRadius: radius, style: .continuous)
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
      // What's filled lies on top. Beside the line it would have a say in how wide that is, and never let it get narrower again.
      Capsule().fill(.white.opacity(0.22))
        .overlay(alignment: .leading) { Capsule().fill(.white.opacity(0.3)).frame(width: width * part(model.loaded, of: length)) }
        .overlay(alignment: .leading) { Capsule().fill(.white).frame(width: max(width * part(time, of: length), isHeld ? 16 : 8)) }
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

  /// Between 0 and 1, also while the player doesn't know yet how long the film is.
  private func part(_ time: Double, of length: Double) -> CGFloat {
    let part = time / length
    return part.isFinite ? min(max(part, 0), 1) : 0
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
