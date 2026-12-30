import SwiftUI

/// The animation a new install opens with, drawn for any moment of it.
///
/// A small gold arrow drops in and waits to be thrown down, the icon's colours flood in behind it, and the flood opens into a
/// tunnel of arrows. The last arrow has the background's own colour: it carries everything else off the
/// screen, so the icon ends up alone. Then a pen writes the welcome.
struct FirstLaunchFilm {
  /// Shrinking from the whole screen into the main window, in the film's own coordinates.
  struct Handoff {
    /// 0…1, at an even pace.
    var progress: CGFloat
    var window: CGRect
    /// The same arrow in the main window's empty list.
    var arrow: CGRect?
  }

  /// Right before the first colour pours in, which is where the arrow leads to.
  static let begins: TimeInterval = 1.5
  /// When the icon has arrived and the writing is about to begin, which is where Skip goes.
  static let arrives: TimeInterval = 8.2
  static let ends = Handwriting.ends + 0.1
  /// The icon touches down, and then light passes over it.
  static let lands: TimeInterval = 8.3
  /// When the light has passed, and nothing but the writing would follow.
  static let settles: TimeInterval = 9.8
  /// Any moment after everything has come to rest.
  static let rest = ends + 1

  let size: CGSize
  let isDark: Bool
  /// Where it starts and ends instead, if it does so on a page.
  var logo: CGRect?

  private typealias Tone = ArrowArtwork.Tone
  private var width: CGFloat { size.width }
  private var height: CGFloat { size.height }
  private var ground: Color { isDark ? Color(red: 0.02, green: 0.02, blue: 0.027) : .white }
  private var ink: Color { isDark ? .white : Color(red: 0.043, green: 0.043, blue: 0.051) }

  /// The gold arrow while it's thrown. See `ArrowThrow`.
  struct Throw {
    /// How far it is from the middle of the screen, how fast it goes, in points and points a second, and how much longer it is than usual.
    var y: CGFloat, speed: CGFloat, stretch: CGFloat
  }

  /// - Parameter time: Nil while the arrow waits and nothing has poured in yet.
  func draw(_ context: GraphicsContext, at time: TimeInterval?, thrown: Throw? = nil, handoff: Handoff? = nil) {
    if let handoff { return draw(context, handoff) }
    guard let time else {
      context.fill(Path(CGRect(origin: .zero, size: size)), with: .color(ground))
      if let thrown { herald(context, thrown) }
      return
    }
    if let logo {
      // The page is behind it all, so nothing is painted where that can be seen.
      if time < Self.flooded { open(context, time, logo) }
      dive(context, time)
      return shine(context, time)
    }
    let screen = Path(CGRect(origin: .zero, size: size))
    context.fill(screen, with: .color(ground))
    if time < Self.flooded {
      flood(context, time)
    } else if time < 6.6 {
      // The last colour stays until the tunnel fills the screen.
      context.fill(screen, with: .color(flat(ArrowArtwork.layers[5]).color))
    }
    if let thrown, time < Self.flooded { herald(context, thrown) }
    dive(context, time)
    shine(context, time)
    write(context, time)
  }

  // MARK: Easing

  /// How far `time` is from `start` to `end`, 0…1.
  private func part(_ time: TimeInterval, _ start: TimeInterval, _ end: TimeInterval) -> CGFloat {
    CGFloat(min(1, max(0, (time - start) / (end - start))))
  }
  private func mix(_ a: CGFloat, _ b: CGFloat, _ k: CGFloat) -> CGFloat { a + (b - a) * k }
  private func ease(_ k: CGFloat) -> CGFloat { k < 0.5 ? 4 * k * k * k : 1 - pow(2 - 2 * k, 3) / 2 }

  // MARK: Arrows

  // The icon's artwork: every layer shrinks towards one point.
  private static let meeting = CGPoint(x: 512, y: 764)
  private static let top: CGFloat = 192
  private static let tall: CGFloat = 616

  /// The finished icon: how tall it is, and where its layers meet.
  private var icon: (height: CGFloat, meeting: CGPoint) {
    let tall = min(height * 0.40, width * 0.6)
    return (tall, CGPoint(x: width / 2, y: height * 0.34 + tall * ((Self.meeting.y - Self.top) / Self.tall - 0.5)))
  }

  /// Where the icon ends up: in the middle, or in the logo's place.
  private var home: (height: CGFloat, meeting: CGPoint) {
    guard let logo else { return icon }
    return (logo.height, CGPoint(x: logo.midX, y: logo.midY + logo.height * ((Self.meeting.y - Self.top) / Self.tall - 0.5)))
  }

  /// A layer's colour where it's so close that its gradient can't be seen.
  private func flat(_ layer: ArrowArtwork.Layer) -> Tone { blend(layer.top, layer.bottom, 0.92) }
  private func blend(_ a: Tone, _ b: Tone, _ k: Double) -> Tone {
    Tone(red: a.red + (b.red - a.red) * k, green: a.green + (b.green - a.green) * k, blue: a.blue + (b.blue - a.blue) * k)
  }
  private func dim(_ tone: Tone, _ k: Double) -> Tone { Tone(red: tone.red * k, green: tone.green * k, blue: tone.blue * k) }

  private func place(_ context: GraphicsContext, _ point: CGPoint, _ scale: CGSize, _ turn: CGFloat) -> GraphicsContext {
    var context = context
    context.translateBy(x: point.x, y: point.y)
    if turn != 0 { context.rotate(by: .radians(turn)) }
    context.scaleBy(x: scale.width, y: scale.height)
    context.translateBy(x: -Self.meeting.x, y: -Self.meeting.y)
    return context
  }

  /// An arrow without what a smaller one inside it hides. There are dozens of them as large as the screen in the tunnel, and painting all of
  /// each is more than a computer can do for every picture.
  /// - Parameters:
  ///   - inside: How large the smaller one is, compared to this one.
  ///   - turn: How it's turned, compared to this one.
  ///   - lift: How far it's moved up, in the artwork's units.
  private static func rim(_ inside: CGFloat, turn: CGFloat = 0, lift: CGFloat = 0) -> Path {
    var path = ArrowArtwork.outline
    path.addPath(
      ArrowArtwork.outline,
      transform: CGAffineTransform(translationX: meeting.x, y: meeting.y - lift).rotated(by: turn).scaledBy(x: inside, y: inside).translatedBy(x: -meeting.x, y: -meeting.y))
    return path
  }

  /// The two parts of a shadow: how much larger than the arrow they are, how dark, and what of them looks out from under it.
  private static let shades: [(grow: CGFloat, dark: Double, rim: Path)] = [(1.055, 0.10), (1.028, 0.16)].map { ($0.0, $0.1, rim(0.975 / $0.0, lift: 6 / $0.0)) }

  /// One arrow whose layers would meet at `point`. `scale` is in points for each unit of the artwork.
  /// - Parameter hidden: The next arrow, which hides what's behind it: how large it is and how it's turned, compared to this one.
  private func arrow(
    _ context: GraphicsContext, _ colors: (top: Tone, bottom: Tone), at point: CGPoint, scale: CGFloat, stretch: CGFloat = 1,
    turn: CGFloat = 0, opacity: CGFloat = 1, edge: Double = 0.34, edgeWidth: CGFloat = 1.6, shade: Double = 0, hidden: (scale: CGFloat, turn: CGFloat)? = nil
  ) {
    guard scale > 0, opacity > 0 else { return }
    // A soft shade on whatever is behind it, like cut paper.
    if shade > 0 {
      for (grow, dark, rim) in Self.shades {
        let wide = scale * grow
        let shadow = place(context, CGPoint(x: point.x, y: point.y + scale * 6), CGSize(width: wide, height: wide), turn)
        // The arrow lies on most of it.
        if opacity < 1 { shadow.fill(ArrowArtwork.outline, with: .color(.black.opacity(dark * shade))) } else {
          shadow.fill(rim, with: .color(.black.opacity(dark * shade)), style: FillStyle(eoFill: true))
        }
      }
    }
    var placed = place(context, point, CGSize(width: scale / stretch.squareRoot(), height: scale * stretch), turn)
    placed.opacity *= opacity
    let shape = hidden.map { Self.rim($0.scale * 0.985, turn: $0.turn) } ?? ArrowArtwork.outline, style = FillStyle(eoFill: hidden != nil)
    if scale * Self.tall > height * 4 {
      placed.fill(shape, with: .color(blend(colors.top, colors.bottom, 0.92).color), style: style)
    } else {
      placed.fill(
        shape,
        with: .linearGradient(
          Gradient(colors: [colors.top.color, colors.bottom.color]), startPoint: CGPoint(x: 0, y: Self.top),
          endPoint: CGPoint(x: 0, y: Self.top + Self.tall)), style: style)
    }
    if edge > 0 { placed.stroke(ArrowArtwork.outline, with: .color(.white.opacity(edge)), lineWidth: min(5, edgeWidth / scale)) }
  }

  // MARK: Scenes

  /// The gold arrow, where a finger has it or where it was thrown.
  private func herald(_ context: GraphicsContext, _ thrown: Throw) {
    let gold = ArrowArtwork.layers[5], tall = Self.gold(size), scale = tall / Self.tall, y = height * 0.5 + thrown.y
    guard y < height + tall * 3, y > -tall * 3 else { return }
    // Its artwork is held at a point near its lower end, and it hangs by its middle.
    let middle = CGPoint(x: width / 2, y: y + tall * ((Self.meeting.y - Self.top) / Self.tall - 0.5))
    // It leaves a trail when it's fast.
    let fast = min(max(abs(thrown.speed) / height - 0.7, 0) / 2.6, 1)
    if fast > 0 {
      for ghost in stride(from: CGFloat(7), to: 0, by: -1) {
        arrow(
          context, (gold.top, gold.bottom), at: CGPoint(x: middle.x, y: middle.y - ghost * tall * 0.4 * fast * (thrown.speed < 0 ? -1 : 1)), scale: scale * (1 - ghost * 0.03),
          stretch: 1 + thrown.stretch, opacity: 0.16 * (1 - ghost / 8) * fast, edge: 0)
      }
    }
    // Soft light below it, in its own colour.
    var glow = context
    glow.addFilter(.shadow(color: gold.bottom.color.opacity(0.35), radius: tall * 0.16, y: tall * 0.09))
    arrow(glow, (gold.top, gold.bottom), at: middle, scale: scale, stretch: 1 + thrown.stretch)
  }

  /// How tall the gold arrow is.
  static func gold(_ size: CGSize) -> CGFloat { min(max(min(size.width, size.height) * 0.18, 64), 150) }

  /// When each colour starts to pour in, faster and faster.
  private static let pours: [TimeInterval] = [1.52, 2.00, 2.42, 2.78, 3.08, 3.34]
  private static let flooded: TimeInterval = 4.4

  private func flood(_ context: GraphicsContext, _ time: TimeInterval) {
    let scale = max(width / 300, height / 390) * 2.7  // fills the screen once it has landed
    let covering = Self.pours.lastIndex { time > $0 + 1 } ?? 0
    // The point of the first arrow is just above the screen when it starts, so that none of it is there all at once.
    let above = -(ArrowArtwork.outline.boundingRect.maxY - Self.meeting.y + 14) * scale
    for index in covering..<Self.pours.count where time > Self.pours[index] {
      let layer = ArrowArtwork.layers[index], fallen = 1 - pow(1 - part(time, Self.pours[index], Self.pours[index] + 1), 2.6)
      arrow(
        context, (layer.top, layer.bottom),
        at: CGPoint(x: width / 2, y: mix(above, height + max(height, width * 0.62) * 1.02, fallen)), scale: scale,
        turn: sin(CGFloat(index) * 2.1) * 0.05 * (1 - fallen), edge: 0.30, shade: 1)
    }
  }

  /// The logo lifts off the page and comes closer, until its innermost colour fills the screen.
  private func open(_ context: GraphicsContext, _ time: TimeInterval, _ logo: CGRect) {
    let starts = Self.begins + 0.16, home = home, small = home.height / Self.tall, layers = ArrowArtwork.layers
    let near = max(width / 300, height / 390) * 2.7 / layers[5].scale  // the gold fills the screen
    // Every moment it grows by the same part of its size, which is what coming closer looks like. It ducks a little before it jumps.
    let k = pow(part(time, starts, 4.75), 0.8), closer = k * k * (3 - 2 * k)
    let scale = small * pow(near / small, closer) * (1 - 0.13 * sin(part(time, Self.begins, Self.begins + 0.42) * .pi))
    // It opens around the middle of the gold, which is above the point where the layers meet.
    let center = CGPoint(x: width / 2, y: height / 2), below = (height + max(height, width * 0.62) * 1.02 - center.y) / near
    let moved = ease(part(time, starts, starts + 1.6))
    let focus = CGPoint(x: mix(home.meeting.x, center.x, moved), y: mix(home.meeting.y - below * small, center.y, moved))
    let turn = sin(part(time, starts, starts + 1.7) * .pi) * (home.meeting.x < center.x ? -0.12 : 0.12)
    let point = CGPoint(x: focus.x - sin(turn) * below * scale, y: focus.y + cos(turn) * below * scale)
    let lifted = part(time, Self.begins, starts + 0.5), nearest = layers.indices.last { covers(point, scale * layers[$0].scale, turn) } ?? 0
    for index in nearest..<layers.count {
      let layer = layers[index]
      arrow(
        context, (layer.top, layer.bottom), at: point, scale: scale * layer.scale, turn: turn, edge: scale * layer.scale * Self.tall > height * 2.6 ? 0 : Double(mix(0.28, 0.34, lifted)),
        edgeWidth: mix(home.height / 110, 1.6, lifted), shade: Double(lifted), hidden: index < 5 ? (scale: layers[index + 1].scale / layer.scale, turn: 0) : nil)
    }
    // From here on it's one even colour, like in the tunnel.
    let even = part(time, 4, Self.flooded)
    if even > 0 { context.fill(Path(CGRect(origin: .zero, size: size)), with: .color(flat(layers[5]).color.opacity(even))) }
  }

  /// How large the arrow `depth` layers in is. The icon's own spacing carries on in both directions.
  private func scale(at depth: CGFloat) -> CGFloat {
    let layers = ArrowArtwork.layers
    if depth <= 0 { return pow(1.262, -depth) }
    if depth >= 5 { return layers[5].scale * pow(0.64, depth - 5) }
    let index = Int(depth), a = layers[index].scale, b = layers[index + 1].scale
    return a * pow(b / a, depth - CGFloat(index))
  }

  /// The flood opens into a tunnel, and the tunnel into the icon. Arrow -1 has the background's colour.
  private func dive(_ context: GraphicsContext, _ time: TimeInterval) {
    let begins = 3.72, lands = 8.35, first = -25, progress = part(time, begins, lands)
    guard progress > 0 else { return }
    let icon = icon, home = home, unit = icon.height / Self.tall, landed = ease(logo == nil ? part(time, 5.6, lands - 0.2) : part(time, 6.2, lands))
    let ahead = 38 * pow(1 - pow(progress, 1.22), 3)
    let point = CGPoint(x: mix(width / 2, home.meeting.x, landed), y: mix(height * 0.5, home.meeting.y, landed))
    let leaving = 22 * pow(part(time, 6.15, 7.75), 2.2), calm = 1 - ease(part(time, 5.6, 7.6)), sway = sin(time * 1.25) * 0.13 * calm
    let settle = (1 + sin(part(time, lands - 0.55, lands + 0.35) * .pi) * 0.05) * pow(home.height / icon.height, landed)
    func position(_ number: Int) -> (depth: CGFloat, scale: CGFloat, turn: CGFloat) {
      let depth = CGFloat(number) + ahead - (number < 0 ? leaving : 0)
      return (depth, scale(at: depth) * unit * (number < 0 ? 1 : settle), sway * min(1.6, max(0, 1 - depth / 10)))
    }
    // Whatever is behind an arrow that fills the screen needn't be drawn.
    let nearest = (first...0).last { number in
      let place = position(number)
      return covers(point, place.scale, place.turn)
    }
    // On a page, the gold stays until the arrows cover the screen. The opening in the last one is tiny then, and from there on the page can be seen through it.
    let isOpen = logo != nil && nearest != nil
    if logo != nil, !isOpen, time >= Self.flooded { context.fill(Path(CGRect(origin: .zero, size: size)), with: .color(flat(ArrowArtwork.layers[5]).color)) }
    for number in (nearest ?? first)...5 {
      let (depth, scale, turn) = position(number)
      guard scale * Self.tall > 1.5 else { continue }
      let opacity = min(1, (scale * Self.tall - 1.5) / 8)
      // Those that are very small shine through, and hide nothing.
      let next = number < 5 ? position(number + 1) : nil
      let hidden = next.flatMap { $0.scale * Self.tall > 12 ? (scale: $0.scale / scale, turn: $0.turn - turn) : nil }
      if number == -1, isOpen { continue }
      if number == -1 {
        let hole = place(context, point, CGSize(width: scale, height: scale), turn)
        hole.fill(hidden.map { Self.rim($0.scale * 0.985, turn: $0.turn) } ?? ArrowArtwork.outline, with: .color(ground.opacity(opacity)), style: FillStyle(eoFill: hidden != nil))
        continue
      }
      let layer = ArrowArtwork.layers[number < 0 ? (((number + 1) % 6) + 6) % 6 : number]
      let far = mix(1, 0.42, min(1, max(0, (depth - 4) / 9)))
      let light = number < 0 ? far : mix(far, 1, ease(part(time, 6.4, 7.6)))
      arrow(
        context, (dim(layer.top, light), dim(layer.bottom, light)), at: point, scale: scale, turn: turn, opacity: opacity,
        edge: scale * Self.tall > height * 2.6 ? 0 : Double(mix(0.34, logo == nil || number < 0 ? 0.34 : 0.28, landed)),
        edgeWidth: mix(1.6, logo == nil || number < 0 ? 1.6 : home.height / 110, landed),
        shade: number < 0 ? 1 : number == 0 ? calm : calm * 0.9 + (logo == nil ? 0.1 : 0.1 * (1 - landed)), hidden: hidden)
    }
  }

  private func covers(_ point: CGPoint, _ scale: CGFloat, _ turn: CGFloat) -> Bool {
    // Most are far too small, which is quicker to find out.
    guard scale * Self.tall > height else { return false }
    let c = cos(turn), s = sin(turn)
    return [CGPoint(x: 0, y: 0), CGPoint(x: width, y: 0), CGPoint(x: 0, y: height), CGPoint(x: width, y: height)].allSatisfy { corner in
      let x = (corner.x - point.x) / scale, y = (corner.y - point.y) / scale
      return ArrowArtwork.outline.contains(CGPoint(x: Self.meeting.x + x * c + y * s, y: Self.meeting.y - x * s + y * c))
    }
  }

  /// Light passes over the finished icon.
  private func shine(_ context: GraphicsContext, _ time: TimeInterval) {
    let progress = part(time, 8.45, 9.75)
    guard progress > 0, progress < 1 else { return }
    let icon = home, scale = icon.height / Self.tall, y = mix(Self.top - 260, Self.top + Self.tall + 260, ease(progress))
    var light = place(context, icon.meeting, CGSize(width: scale, height: scale), 0)
    light.clip(to: ArrowArtwork.outline)
    light.blendMode = .overlay
    light.fill(
      Path(CGRect(x: 0, y: 0, width: 1024, height: 1024)),
      with: .linearGradient(
        Gradient(colors: [.white.opacity(0), .white.opacity(0.55), .white.opacity(0)]), startPoint: CGPoint(x: 0, y: y - 150),
        endPoint: CGPoint(x: 90, y: y + 150)))
  }

  /// The pen writes the welcome.
  private func write(_ context: GraphicsContext, _ time: TimeInterval) {
    guard time > Handwriting.begins else { return }
    #if os(macOS)
    let bounds = Handwriting.bounds, wide = min(width * 0.62, height * 1.04), scale = wide / bounds.width
    #else
    // Held upright there's less room beside the words.
    let bounds = Handwriting.bounds, wide = min(width * (height > width ? 0.82 : 0.62), height * 1.04), scale = wide / bounds.width
    #endif
    var pen = context
    pen.translateBy(x: width / 2 - wide / 2, y: height * 0.735)
    pen.scaleBy(x: scale, y: scale)
    pen.translateBy(x: -bounds.minX, y: 0)
    for stroke in Handwriting.strokes where time > stroke.start {
      let k = part(time, stroke.start, stroke.start + stroke.duration), drawn = k < 0.5 ? 2 * k * k : 1 - 2 * (1 - k) * (1 - k)
      var line = pen
      line.opacity *= min(1, (time - stroke.start) / 0.09)
      for piece in k < 1 ? stroke.written(drawn) : stroke.pieces.map(\.path) {
        line.stroke(piece, with: .color(ink), style: StrokeStyle(lineWidth: Handwriting.penWidth, lineCap: .round, lineJoin: .round))
      }
    }
  }

  // MARK: Into the app

  /// The screen shrinks to the main window while the icon glides to its place in the empty list; then the
  /// real window, which has been behind it all along, shows through.
  private func draw(_ context: GraphicsContext, _ handoff: Handoff) {
    let moved = CGFloat(UnitCurve.bezier(startControlPoint: UnitPoint(x: 0.42, y: 0), endControlPoint: UnitPoint(x: 0.12, y: 1)).value(at: handoff.progress))
    let time = TimeInterval(handoff.progress), window = handoff.window
    let card = CGRect(
      x: mix(0, window.minX, moved), y: mix(0, window.minY, moved), width: mix(width, window.width, moved),
      height: mix(height, window.height, moved))
    var ground = context
    ground.opacity = 1 - part(time, 0.66, 0.98)
    ground.fill(Path(roundedRect: card, cornerRadius: 26 * min(1, moved * 3), style: .continuous), with: .color(self.ground))

    // The writing lifts away first.
    var writing = context
    writing.opacity = 1 - part(time, 0, 0.26)
    writing.translateBy(x: 0, y: -height * 0.03 * part(time, 0, 0.3))
    if writing.opacity > 0 { write(writing, Self.rest) }

    let icon = icon, target = handoff.arrow ?? CGRect(x: window.midX - 32, y: window.midY - 96, width: 64, height: 64)
    let tall = mix(icon.height, target.height, moved), offset = (Self.meeting.y - Self.top) / Self.tall - 0.5
    let start = icon.meeting.y - icon.height * offset  // the middle of the arrow
    let point = CGPoint(x: mix(width / 2, target.midX, moved), y: mix(start, target.midY, moved) + tall * offset)
    for layer in ArrowArtwork.layers {
      arrow(
        context, (layer.top, layer.bottom), at: point, scale: tall / Self.tall * layer.scale,
        opacity: 1 - part(time, handoff.arrow == nil ? 0.5 : 0.86, 1), edge: Double(mix(0.34, 0.28, moved)), edgeWidth: mix(1.6, 0.58, moved))
    }
  }
}
