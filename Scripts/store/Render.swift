import AppKit
import SwiftUI

/// Makes the pictures for the App Store, the Mac App Store and Google Play out of real screens of the app:
///
///     Scripts/store/render.sh [part of a set's name]
///
/// `listing.json` says which screens there are, what's written above them and how large each store wants them. All pictures of a set are
/// parts of one: sheets of matte paper in the warm colours of Swirl's arrow, which go on from each to the next.
struct Listing: Decodable {
  struct Shot: Decodable {
    /// The title has the line break it gets on an upright picture. Without one there's nothing but the device.
    let file: String, screen: String, title: String, detail: String, alt: String
    /// A second device, behind the first.
    let behind: String?
    /// How far each half of a foldable is turned towards the viewer, in degrees. It stands half open then.
    let bend: Double?
    /// The same device closed, beside the open one.
    let closed: String?
  }
  struct Size: Decodable { let width: CGFloat, height: CGFloat, folder: String, prefix: String }
  /// The device around the screens: its maker's own picture of it, from Vendor/Devices.
  struct Device: Decodable {
    let image: String
    /// Where its display is in that picture, and how round its corners are.
    let x: CGFloat, y: CGFloat, width: CGFloat, height: CGFloat, corner: CGFloat
    /// If those on the trailing side are rounder, as on the outside of a foldable.
    let trailingCorner: CGFloat?
    /// What covers the display, such as a camera, if that isn't in the picture itself.
    let mask: String?
    /// Where the device itself begins in its artwork, from the left.
    let edge: CGFloat?
    /// How large a pixel of it is beside those of the open device, if this is the closed one.
    let scale: CGFloat?
    /// The status bar's clock on an emulator is nearer to the edge than on the device: how large its corner is, and how far it moves.
    struct Clock: Decodable { let width: Int, height: Int, shift: Int }
    let clock: Clock?
  }
  struct Group: Decodable {
    let name: String, screens: String, font: String
    /// A Mac's window comes without one.
    let device: Device?
    /// How a foldable looks when it's closed.
    let closed: Device?
    let sizes: [Size]
    let shots: [Shot]
  }
  let sets: [Group]
}

/// A colour that can be mixed and measured.
struct Shade {
  let red: Double, green: Double, blue: Double
  init(_ red: Double, _ green: Double, _ blue: Double) { (self.red, self.green, self.blue) = (red, green, blue) }
  init(_ tone: ArrowArtwork.Tone) { self.init(tone.red, tone.green, tone.blue) }
  var color: Color { Color(.displayP3, red: red, green: green, blue: blue) }

  func mixed(_ other: Shade, _ amount: Double) -> Shade {
    Shade(red + (other.red - red) * amount, green + (other.green - green) * amount, blue + (other.blue - blue) * amount)
  }
  private var luminance: Double {
    func linear(_ value: Double) -> Double { value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4) }
    return 0.229 * linear(red) + 0.692 * linear(green) + 0.079 * linear(blue)
  }
  func contrast(to other: Shade) -> Double {
    let (a, b) = (luminance, other.luminance)
    return (max(a, b) + 0.05) / (min(a, b) + 0.05)
  }

  static let white = Shade(1, 1, 1)
  /// A matte, warm charcoal. It's a little lighter than the app, so that dark windows and devices stand out without an outline.
  static let ink = Shade(0.112, 0.099, 0.089)
}

/// The part of the panorama behind one picture: sheets of matte paper, one lying on the other, in the warm colours from the middle of Swirl's
/// arrow. Their edges are drawn by where they are in the whole, so they go on seamlessly in the next picture. At the end the paper is light.
struct Panorama: View {
  let size: CGSize, index: Int, count: Int
  /// How far down the first sheet starts, from the top (0) to the bottom (1).
  let top: CGFloat
  var endsLight = true

  private struct Sheet {
    let color: Shade
    /// Between the first sheet (0) and the bottom (1), how high its waves are, and where they begin.
    let place: CGFloat, height: CGFloat, start: CGFloat
  }
  private static let sheets = [
    Sheet(color: Shade(0.190, 0.134, 0.106), place: 0.10, height: 0.050, start: 0.3), Sheet(color: Shade(0.300, 0.155, 0.102), place: 0.34, height: 0.056, start: 2.2),
    Sheet(color: Shade(0.545, 0.262, 0.158), place: 0.60, height: 0.048, start: 4.4), Sheet(color: Shade(0.790, 0.530, 0.300), place: 0.835, height: 0.034, start: 0.9),
  ]
  private static let light = [Shade(0.890, 0.852, 0.790), Shade(0.957, 0.938, 0.902)]

  /// The edge of a sheet at a place in the whole, which is measured in pictures.
  private func edge(_ sheet: Sheet, _ x: CGFloat) -> CGFloat {
    let turn = 2 * CGFloat.pi, long = sin(turn * x / 2.7 + sheet.start), short = sin(turn * x / 1.23 + sheet.start * 1.7)
    return top + (1 - top) * sheet.place + sheet.height * (long + 0.32 * short)
  }
  /// The light sheet comes up from below in the last picture, in one long curve.
  private func dawn(_ x: CGFloat, later: CGFloat) -> CGFloat {
    let way = min(max((x - (CGFloat(count) - 1.42) - later) / 1.36, 0), 1), rise = way * way * (3 - 2 * way)
    return 1.08 - rise * (1.08 - top - 0.02)
  }

  var body: some View {
    Canvas { context, canvas in
      context.fill(Path(CGRect(origin: .zero, size: canvas)), with: .color(Shade.ink.color))
      for sheet in Self.sheets { lay(context, sheet.color) { edge(sheet, $0) } }
      if endsLight { for (number, color) in Self.light.enumerated() { lay(context, color) { dawn($0, later: CGFloat(number) * 0.17) } } }
    }
  }

  private func lay(_ context: GraphicsContext, _ color: Shade, edge: (CGFloat) -> CGFloat) {
    var line = Path(), sheet = Path()
    let step = max(2, size.width / 330), far = size.width * 0.1
    for x in stride(from: -far, through: size.width + far, by: step) {
      let point = CGPoint(x: x, y: edge(CGFloat(index) + x / size.width) * size.height)
      if x == -far { line.move(to: point) } else { line.addLine(to: point) }
    }
    sheet.addPath(line)
    sheet.addLine(to: CGPoint(x: size.width + far, y: size.height * 1.2))
    sheet.addLine(to: CGPoint(x: -far, y: size.height * 1.2))
    sheet.closeSubpath()
    var paper = context
    // It lies on the one behind it.
    paper.addFilter(.shadow(color: .black.opacity(0.34), radius: size.height * 0.0075, y: -size.height * 0.0015))
    paper.fill(sheet, with: .color(color.color))
  }
}

/// A screen in the device that it's shown on.
struct Shown {
  let screen: NSImage, device: Listing.Device?, frame: NSImage?, mask: NSImage?
  /// `upright` gives every picture its number of pixels as its size.
  var size: CGSize { frame?.size ?? screen.size }
}

struct Picture: View {
  let group: Listing.Group, shot: Listing.Shot, size: Listing.Size, index: Int, screen: Shown, behind: Shown?, closed: Shown?

  /// Words that fit on one line above something wide do so above something square, too.
  private var isWide: Bool { size.width >= size.height }
  /// What the words are measured by. On the outer screen of a foldable there's less height for them than on a phone.
  private var unit: CGFloat { isWide ? size.height * 0.62 : size.width / size.height > 0.6 ? size.height * 0.47 : size.width }
  /// How much of the height is for words.
  private var caption: CGFloat { isWide ? 0.200 : 0.242 }
  /// From the edge of the picture to the words.
  private var margin: CGFloat { isWide ? size.width * 0.075 : size.width * 0.085 }

  private static let words = Shade(0.972, 0.955, 0.925), quiet = Shade(0.655, 0.620, 0.575)
  /// The lowest contrast that any of the words has. It should be at least 4.5.
  var contrast: Double { min(Self.words.contrast(to: .ink), Self.quiet.contrast(to: .ink)) }

  var body: some View {
    let edge = size.height * (isWide ? 0.050 : 0.042)
    let room = CGSize(width: size.width - 2 * margin * (isWide ? 1 : 0.9), height: size.height * (1 - caption) - edge)
    ZStack(alignment: .top) {
      Panorama(size: CGSize(width: size.width, height: size.height), index: index, count: group.shots.count, top: caption + (isWide ? 0.04 : 0.10))
      if shot.title.isEmpty {
        let whole = CGSize(width: size.width * 0.86, height: size.height * 0.86)
        stage(whole).frame(width: size.width, height: size.height)
      } else {
        VStack(spacing: 0) {
          text(from: start(room)).frame(width: size.width, height: size.height * caption, alignment: .bottomLeading)
          stage(room).frame(width: room.width, height: room.height)
          Spacer(minLength: 0)
        }
      }
    }
    .frame(width: size.width, height: size.height)
    .environment(\.colorScheme, .dark)
  }

  private func font(_ points: CGFloat, _ weight: Font.Weight) -> Font {
    group.font == "system" ? .system(size: points, weight: weight) : .custom(group.font, fixedSize: points).weight(weight)
  }

  /// The words start where the device does, if it's a wide one.
  private func start(_ room: CGSize) -> CGFloat {
    guard isWide, behind == nil else { return margin }
    if let closed { return (size.width - pair(closed, room).width) / 2 }
    let fit = min(room.width / screen.size.width, room.height / screen.size.height)
    return (size.width - screen.size.width * fit) / 2 + (group.device?.edge ?? 0) * fit
  }

  /// On a wide picture there's room for all of it on one line.
  private var title: String { isWide ? shot.title.replacing("\n", with: " ") : shot.title }
  private var points: CGFloat { unit * 0.102 }

  /// Whether every line ends as far from the edge as the longest ones begin.
  var fits: Bool {
    func width(_ line: some StringProtocol, _ points: CGFloat, _ weight: NSFont.Weight) -> CGFloat {
      let font = group.font == "system" ? NSFont.systemFont(ofSize: points, weight: weight) : NSFontManager.shared.font(withFamily: group.font, traits: [], weight: weight == .semibold ? 8 : 5, size: points)
      return NSAttributedString(string: String(line), attributes: [.font: font ?? .systemFont(ofSize: points, weight: weight)]).size().width
    }
    let edge = size.height * (isWide ? 0.050 : 0.042)
    let room = CGSize(width: size.width - 2 * margin * (isWide ? 1 : 0.9), height: size.height * (1 - caption) - edge)
    let longest = max(title.split(separator: "\n").map { width($0, points, .semibold) * 0.978 }.max() ?? 0, width(shot.detail, unit * 0.041, .regular))
    return start(room) + longest <= size.width - margin * 0.75
  }

  private func text(from start: CGFloat) -> some View {
    return VStack(alignment: .leading, spacing: unit * 0.024) {
      Text(title).font(font(points, .semibold)).tracking(-points * 0.022).lineSpacing(-points * 0.06).foregroundStyle(Self.words.color)
      Text(shot.detail).font(font(unit * 0.041, .regular)).tracking(-unit * 0.0002).foregroundStyle(Self.quiet.color)
    }
    .multilineTextAlignment(.leading)
    .fixedSize()
    .padding(.leading, start)
    .padding(.bottom, size.height * (isWide ? 0.036 : 0.030))
  }

  // MARK: The device

  @ViewBuilder private func stage(_ room: CGSize) -> some View {
    if let behind {
      // Light and dark, one a little higher than the other.
      let one = CGSize(width: room.width * (isWide ? 0.80 : 0.68), height: room.height * (isWide ? 0.90 : 0.93))
      ZStack {
        device(behind, in: one).frame(width: room.width, height: room.height, alignment: .topTrailing)
        device(screen, in: one).frame(width: room.width, height: room.height, alignment: .bottomLeading)
      }
    } else if let closed {
      let pair = pair(closed, room)
      HStack(alignment: .bottom, spacing: pair.gap) {
        device(closed, in: pair.closed)
        device(screen, in: pair.open)
      }
    } else if let bend = shot.bend, let image = standing(screen, bend) {
      let fit = min(room.width / CGFloat(image.width), room.height / CGFloat(image.height))
      Image(decorative: image, scale: 1).resizable().interpolation(.high).frame(width: CGFloat(image.width) * fit, height: CGFloat(image.height) * fit)
        .shadow(color: .black.opacity(0.34), radius: unit * 0.020, y: unit * 0.022)
    } else {
      device(screen, in: room)
    }
  }

  /// A foldable that stands half open like a book. Its picture is bent at the fold and seen from a little above the middle.
  private func standing(_ shown: Shown, _ bend: Double) -> CGImage? {
    let renderer = ImageRenderer(content: device(shown, in: shown.size, hasShadow: false))
    return renderer.cgImage.flatMap { bent($0, by: bend * .pi / 180) }
  }

  /// How large a closed device and the open one beside it are. Both are to the same scale, as they'd be on a table.
  private func pair(_ closed: Shown, _ room: CGSize) -> (closed: CGSize, open: CGSize, gap: CGFloat, width: CGFloat) {
    // Its maker's pictures count the pixels of each display, and those aren't equally close together.
    let scale = (group.closed?.scale ?? 1), gap = unit * 0.09
    let fit = min((room.width - gap) / (closed.size.width * scale + screen.size.width), room.height / max(closed.size.height * scale, screen.size.height))
    let small = CGSize(width: closed.size.width * scale * fit, height: closed.size.height * scale * fit), large = CGSize(width: screen.size.width * fit, height: screen.size.height * fit)
    return (small, large, gap, small.width + gap + large.width)
  }

  private func device(_ shown: Shown, in room: CGSize, hasShadow: Bool = true) -> some View {
    let whole = shown.size, frame = shown.frame, mask = shown.mask
    let fit = min(room.width / whole.width, room.height / whole.height)
    let corner = (shown.device?.corner ?? 0) * fit, trailing = (shown.device?.trailingCorner ?? shown.device?.corner ?? 0) * fit
    let glass = UnevenRoundedRectangle(topLeadingRadius: corner, bottomLeadingRadius: corner, bottomTrailingRadius: trailing, topTrailingRadius: trailing, style: .continuous)
    // Where the display is on the picture.
    let display = shown.device.map { device in
      CGRect(x: device.x, y: device.y, width: device.width, height: device.height)
    } ?? CGRect(origin: .zero, size: whole)
    return ZStack(alignment: .topLeading) {
      if frame != nil {
        // The glass goes on under the frame, or the background would shine through between the two.
        glass.fill(.black)
          .frame(width: display.width * fit + 4, height: display.height * fit + 4)
          .offset(x: display.minX * fit - 2, y: display.minY * fit - 2)
      }
      ZStack(alignment: .topLeading) {
        Image(nsImage: shown.screen).resizable().interpolation(.high)
        if let mask { Image(nsImage: mask).resizable().interpolation(.high) }
      }
      .frame(width: display.width * fit, height: display.height * fit)
      .clipShape(glass)
      .offset(x: display.minX * fit, y: display.minY * fit)
      if let frame { Image(nsImage: frame).resizable().interpolation(.high).frame(width: whole.width * fit, height: whole.height * fit) }
    }
    .frame(width: whole.width * fit, height: whole.height * fit)
    // No light edges and no halos: only the short shadow of something that lies on paper.
    .shadow(color: .black.opacity(hasShadow ? 0.30 : 0), radius: hasShadow ? unit * 0.014 : 0, y: hasShadow ? unit * 0.010 : 0)
  }
}

/// Bends a picture around the upright line in its middle, both sides towards the viewer, with the soft curve that a folding display has there.
private func bent(_ image: CGImage, by angle: Double) -> CGImage? {
  let width = image.width, height = image.height, fine = 2
  func canvas(_ width: Int, _ height: Int) -> CGContext? {
    CGContext(
      data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
  }
  guard let flat = canvas(width, height) else { return nil }
  flat.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
  guard let source = flat.data?.assumingMemoryBound(to: UInt8.self) else { return nil }

  // Half of the surface, from the fold outwards: where each part of it is, and how much nearer than the fold.
  let half = Double(width) / 2, curve = Double(width) * 0.055, eye = Double(width) * 2.4, above = Double(height) * 0.30, step = 0.25
  var places: [(across: Double, nearer: Double)] = [], x = 0.0, z = 0.0
  for index in 0...Int(half / step) {
    let nearer = eye / (eye - z)
    places.append((x * nearer, nearer))
    let turned = angle * min(Double(index) * step / curve, 1)
    x += cos(turned) * step
    z += sin(turned) * step
  }
  let reach = places.last!.across, nearest = places.last!.nearer
  // The eye is above the middle, so the lower edges come forward more than the upper ones go up.
  let top = -(Double(height) / 2 - above) * (nearest - 1), low = Double(height) + (Double(height) / 2 + above) * (nearest - 1)
  let level = Double(height) / 2 - above
  let newWidth = Int((reach * 2).rounded(.up)), newHeight = Int((low - top).rounded(.up))
  guard let result = canvas(newWidth, newHeight), let target = result.data?.assumingMemoryBound(to: UInt8.self) else { return nil }

  // Which column of the picture is seen in each fine column of the result.
  var columns: [(from: Double, nearer: Double)?] = [], next = 0
  var outwards: [(from: Double, nearer: Double)] = []
  for column in 0...(Int(reach) * fine + fine) {
    let across = (Double(column) + 0.5) / Double(fine)
    while next < places.count - 1, places[next].across < across { next += 1 }
    outwards.append((Double(next) * step, places[next].nearer))
  }
  for column in 0..<(newWidth * fine) {
    let across = (Double(column) + 0.5) / Double(fine) - Double(newWidth) / 2, place = Int(abs(across) * Double(fine))
    guard abs(across) < reach, place < outwards.count else { columns.append(nil); continue }
    columns.append((half + (across < 0 ? -1 : 1) * outwards[place].from, outwards[place].nearer))
  }
  for row in 0..<newHeight {
    for column in 0..<newWidth {
      var sum = (0.0, 0.0, 0.0, 0.0)
      for part in 0..<fine {
        guard let (from, nearer) = columns[column * fine + part] else { continue }
        for line in 0..<fine {
          let y = (Double(row) + (Double(line) + 0.5) / Double(fine) + top - level) / nearer + level - 0.5, left = from - 0.5
          let y0 = Int(y.rounded(.down)), x0 = Int(left.rounded(.down)), dy = y - Double(y0), dx = left - Double(x0)
          for (py, wy) in [(y0, 1 - dy), (y0 + 1, dy)] where py >= 0 && py < height {
            for (px, wx) in [(x0, 1 - dx), (x0 + 1, dx)] where px >= 0 && px < width {
              let pixel = source + (py * width + px) * 4, weight = wx * wy
              sum.0 += Double(pixel[0]) * weight; sum.1 += Double(pixel[1]) * weight; sum.2 += Double(pixel[2]) * weight; sum.3 += Double(pixel[3]) * weight
            }
          }
        }
      }
      let pixel = target + (row * newWidth + column) * 4, share = 1 / Double(fine * fine)
      pixel[0] = UInt8(min(sum.0 * share, 255)); pixel[1] = UInt8(min(sum.1 * share, 255)); pixel[2] = UInt8(min(sum.2 * share, 255)); pixel[3] = UInt8(min(sum.3 * share, 255))
    }
  }
  return result.makeImage()
}

/// Google Play's banner, from the same paper. Its middle is what's always seen, so the words are there.
struct Banner: View {
  let title: String, detail: String, font: String

  var body: some View {
    ZStack {
      Panorama(size: CGSize(width: 1024, height: 500), index: 0, count: 1, top: 0.70, endsLight: false)
      VStack(spacing: 0) {
        HStack(spacing: 16) {
          PlayIcon().scaleEffect(64 / 512).frame(width: 64, height: 64).clipShape(.rect(cornerRadius: 15, style: .continuous))
          Text("Swirl").font(.custom(font, fixedSize: 40).weight(.semibold)).foregroundStyle(Shade(0.972, 0.955, 0.925).color)
        }
        Text(title).font(.custom(font, fixedSize: 56).weight(.semibold)).tracking(-1.2).lineSpacing(-3).foregroundStyle(Shade(0.972, 0.955, 0.925).color).padding(.top, 22)
        Text(detail).font(.custom(font, fixedSize: 25)).foregroundStyle(Shade(0.905, 0.870, 0.820).color).padding(.top, 12)
      }
      .multilineTextAlignment(.center)
      .frame(width: 660)
      .padding(.bottom, 70)
    }
    .frame(width: 1024, height: 500)
  }
}

/// The app's icon for Google Play, which rounds its corners itself.
struct PlayIcon: View {
  var body: some View {
    ZStack {
      LinearGradient(colors: [Color(white: 0.19), Color(white: 0.05)], startPoint: .top, endPoint: .bottom)
      LayeredArrow(size: 366)
    }
    .frame(width: 512, height: 512)
  }
}

@MainActor
private func save(_ view: some View, width: Int, height: Int, hasAlpha: Bool = false, to url: URL) throws {
  let renderer = ImageRenderer(content: view)
  renderer.scale = 1
  renderer.isOpaque = true
  // Neither store takes transparency in pictures, and both expect sRGB. Google wants the icon in a format with it.
  let alpha: CGImageAlphaInfo = hasAlpha ? .premultipliedLast : .noneSkipLast
  guard let image = renderer.cgImage, let space = CGColorSpace(name: CGColorSpace.sRGB),
    let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space, bitmapInfo: alpha.rawValue)
  else { throw CocoaError(.fileWriteUnknown) }
  precondition(image.width == width && image.height == height, "\(url.lastPathComponent) is \(image.width) × \(image.height)")
  context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
  // When memory is short, the renderer returns a black picture instead of an error. The ink of the background isn't quite black.
  if let data = context.data?.assumingMemoryBound(to: UInt8.self) {
    let corners = [0, (height - 1) * context.bytesPerRow, (width - 1) * 4]
    guard corners.allSatisfy({ Int(data[$0]) + Int(data[$0 + 1]) + Int(data[$0 + 2]) > 6 }) else { fail("\(url.lastPathComponent) came out black. Try again when less is running.") }
  }
  try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
  guard let result = context.makeImage(), let file = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil) else { throw CocoaError(.fileWriteUnknown) }
  CGImageDestinationAddImage(file, result, nil)
  guard CGImageDestinationFinalize(file) else { throw CocoaError(.fileWriteUnknown) }
}

/// A picture the right way up. One of a device on its side is saved upright, with a note to turn it.
private func upright(_ url: URL) -> NSImage? {
  let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceThumbnailMaxPixelSize: 8000]
  guard let source = CGImageSourceCreateWithURL(url as CFURL, nil), let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
  return NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))
}

/// The picture with its clock where the device has it, or without anything there. What's around it has one colour, or it stays as it is.
private func moved(_ image: NSImage, _ clock: Listing.Device.Clock, isEmptied: Bool = false) -> NSImage {
  guard let source = image.cgImage(forProposedRect: nil, context: nil, hints: nil), let space = source.colorSpace,
    let context = CGContext(data: nil, width: source.width, height: source.height, bitsPerComponent: 8, bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue),
    let corner = source.cropping(to: CGRect(x: 0, y: 0, width: clock.width, height: clock.height))
  else { return image }
  context.draw(source, in: CGRect(x: 0, y: 0, width: source.width, height: source.height))
  guard let data = context.data?.assumingMemoryBound(to: UInt8.self) else { return image }
  func color(_ x: Int, _ y: Int) -> [CGFloat] { (0..<3).map { CGFloat(data[y * context.bytesPerRow + x * 4 + $0]) / 255 } }
  let ground = color(2, 2), others = [color(2, clock.height - 3), color(clock.width + clock.shift, 2), color(clock.width + clock.shift, clock.height - 3)]
  guard others.allSatisfy({ zip($0, ground).allSatisfy { abs($0 - $1) < 0.02 } }), let fill = CGColor(colorSpace: space, components: ground + [1]) else { return image }
  context.setFillColor(fill)
  context.fill(CGRect(x: 0, y: source.height - clock.height, width: clock.width, height: clock.height))
  if !isEmptied { context.draw(corner, in: CGRect(x: clock.shift, y: source.height - clock.height, width: clock.width, height: clock.height)) }
  return context.makeImage().map { NSImage(cgImage: $0, size: image.size) } ?? image
}

private func fail(_ message: String) -> Never {
  FileHandle.standardError.write(Data("error: \(message)\n".utf8))
  exit(1)
}

@main
struct Render {
  @MainActor
  static func main() throws {
    let root = URL(filePath: CommandLine.arguments[1]), only = CommandLine.arguments.dropFirst(2).first
    for font in CommandLine.arguments.dropFirst(3) { CTFontManagerRegisterFontsForURL(URL(filePath: font) as CFURL, .process, nil) }
    let listing = try JSONDecoder().decode(Listing.self, from: Data(contentsOf: root.appending(path: "Scripts/store/listing.json")))
    for group in listing.sets where only.map({ $0 == "all" || group.name.contains($0) }) ?? true {
      // Another order gives them other names.
      for size in group.sizes {
        let folder = root.appending(path: size.folder)
        for old in (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        where old.pathExtension == "png" && old.lastPathComponent.hasPrefix(size.prefix) { try FileManager.default.removeItem(at: old) }
      }
      for (index, shot) in group.shots.enumerated() {
        func artwork(_ name: String) -> NSImage {
          guard let image = upright(root.appending(path: "Vendor/Devices/\(name)")) else { fail("Vendor/Devices/\(name) is missing. Run Scripts/store/devices.sh.") }
          return image
        }
        func screen(_ name: String, on device: Listing.Device?) -> Shown {
          Shown(screen: picture(name, on: device), device: device, frame: device.map { artwork($0.image) }, mask: device?.mask.map(artwork))
        }
        func picture(_ name: String, on device: Listing.Device?) -> NSImage {
          let source = root.appending(path: "build/store/\(group.screens)/\(name).png")
          guard let image = upright(source) else { fail("\(source.path) is missing") }
          if let device {
            // A screen from another device would be stretched.
            let shape = image.size.width / image.size.height, display = device.width / device.height
            guard abs(shape / display - 1) < 0.005 else { fail("\(group.screens)/\(name).png doesn't have the shape of the device's display") }
            // On the lock screen, the name of a mobile network is there instead, which has no place in a picture.
            if let clock = device.clock {
              return name == "live" ? moved(image, .init(width: clock.width * 4, height: clock.height, shift: 0), isEmptied: true) : moved(image, clock)
            }
          }
          return image
        }
        for size in group.sizes {
          let picture = Picture(
            group: group, shot: shot, size: size, index: index, screen: screen(shot.screen, on: group.device), behind: shot.behind.map { screen($0, on: group.device) },
            closed: shot.closed.map { screen($0, on: group.closed) })
          guard picture.contrast >= 4.5 else { fail("the words on \(group.name)/\(shot.file) have a contrast of only \(picture.contrast.formatted(.number.precision(.fractionLength(1))))") }
          guard picture.fits else { fail("a line on \(group.name)/\(shot.file) comes too close to the edge") }
          let url = root.appending(path: "\(size.folder)/\(size.prefix)\(index + 1)_\(shot.file).png")
          try save(picture, width: Int(size.width), height: Int(size.height), to: url)
        }
      }
      if group.name == "android-phone" {
        let images = root.appending(path: "Store Pictures/Play Store/Banner and Icon")
        try save(Banner(title: "Torrents, video and\nmusic in one place", detail: "And straight to your own cloud storage", font: group.font), width: 1024, height: 500, to: images.appending(path: "Banner.png"))
        try save(PlayIcon(), width: 512, height: 512, hasAlpha: true, to: images.appending(path: "Icon.png"))
      }
      print("\(group.name): \(group.shots.count) × \(group.sizes.count)")
    }
  }
}
