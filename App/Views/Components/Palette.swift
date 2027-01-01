import AppKit
import SwiftUI

/// Semantic colours, all drawn from the system palette so Swirl follows the accent
/// colour chosen in System Settings and adapts to light, dark and increased-contrast modes.
extension Color {
  /// Downloads and primary progress follow the person's accent colour.
  static var download: Color { .accentColor }
  /// Uploading and seeding.
  static var upload: Color { Color(nsColor: .systemGreen) }
  /// Verifying data on disk.
  static var checking: Color { Color(nsColor: .systemPurple) }
}

extension NSColor {
  /// The window canvas: neutral near-black in Dark Mode and a soft cool grey in Light Mode, where
  /// the white panels and cards on top of it stand out. Pure black or white when Increase Contrast
  /// is on. Unlike the standard window background, it isn't tinted by the desktop picture.
  static let canvas = NSColor(name: "SwirlCanvas") { appearance in
    switch appearance.bestMatch(from: [.aqua, .darkAqua, .accessibilityHighContrastAqua, .accessibilityHighContrastDarkAqua]) {
    case .accessibilityHighContrastDarkAqua: .black
    case .darkAqua: NSColor(srgbRed: 0.067, green: 0.067, blue: 0.071, alpha: 1)
    case .accessibilityHighContrastAqua: .white
    default: NSColor(srgbRed: 0.906, green: 0.918, blue: 0.937, alpha: 1)
    }
  }
}

extension NSColor {
  /// The tone of sheets and other windows of glass: a step above the canvas, as the sidebar is.
  static let sheet = NSColor(name: "SwirlSheet") { appearance in
    switch appearance.bestMatch(from: [.aqua, .darkAqua, .accessibilityHighContrastAqua, .accessibilityHighContrastDarkAqua]) {
    case .accessibilityHighContrastDarkAqua: .black
    case .darkAqua: NSColor(srgbRed: 0.157, green: 0.157, blue: 0.165, alpha: 1)
    case .accessibilityHighContrastAqua: .white
    default: NSColor(srgbRed: 0.949, green: 0.957, blue: 0.969, alpha: 1)
    }
  }
}

extension View {
  /// The whole sheet is one panel of Liquid Glass like the sidebar. By itself, a sheet is grey in the middle and see-through in the
  /// wallpaper's colour at the top and bottom.
  func sheetSurface() -> some View { scrollContentBackground(.hidden).presentationBackground(.clear).background(GlassWindow(cornerRadius: 22)) }

  /// The same for a window with a title bar, which keeps the system's corners.
  func glassWindow() -> some View {
    containerBackground(.clear, for: .window)
      // The title bar would have a lighter strip of its own.
      .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
      .background(GlassWindow(cornerRadius: 0))
  }

  /// Keeps what scrolls below the title bar, which has nothing behind it that would cover it. A view that touches the safe area
  /// scrolls on under the bar, and one that's a point away from it doesn't.
  func belowTitleBar() -> some View { padding(.top, 1) }

  /// A sheet's title, above what scrolls. The system's own title bar would lie on another see-through layer.
  func sheetTitle(_ title: Text) -> some View {
    VStack(spacing: 0) {
      title
        .font(.headline)
        .lineLimit(1)
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 20)
        .padding(.top, 16)
        .accessibilityAddTraits(.isHeader)
      self
    }
  }

  func sheetTitle(_ title: LocalizedStringKey) -> some View { sheetTitle(Text(title)) }
  @_disfavoredOverload func sheetTitle(_ title: String) -> some View { sheetTitle(Text(verbatim: title)) }

  /// Like `sheet`, with Swirl's own surface.
  func appSheet<Content: View>(isPresented: Binding<Bool>, onDismiss: (() -> Void)? = nil, @ViewBuilder content: @escaping () -> Content) -> some View {
    sheet(isPresented: isPresented, onDismiss: onDismiss) { content().sheetSurface() }
  }

  func appSheet<Item: Identifiable, Content: View>(
    item: Binding<Item?>, onDismiss: (() -> Void)? = nil, @ViewBuilder content: @escaping (Item) -> Content
  ) -> some View {
    sheet(item: item, onDismiss: onDismiss) { content($0).sheetSurface() }
  }
}

/// The glass behind a whole window. It's the sidebar's, with a fill of the same tone in front of it: what's behind a window can be
/// anything, and words on it have to stay easy to read. In Light Mode, the dimmed window behind a sheet would make it grey.
struct WindowGlass: View {
  let cornerRadius: CGFloat
  @Environment(\.colorScheme) private var colorScheme
  @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

  var body: some View {
    let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
    shape
      .fill(Color(nsColor: .sheet).opacity(reduceTransparency ? 1 : colorScheme == .dark ? 0.7 : 0.9))
      .glassEffect(.regular, in: shape)
      .ignoresSafeArea()
      .accessibilityHidden(true)
  }
}

/// Makes the window it's in see-through and lays `WindowGlass` behind everything in it. SwiftUI's backgrounds don't reach that far:
/// a sheet's title and buttons lie on a layer of the window itself.
struct GlassWindow: NSViewRepresentable {
  let cornerRadius: CGFloat

  func makeNSView(context: Context) -> Surface { Surface(cornerRadius: cornerRadius) }
  func updateNSView(_ view: Surface, context: Context) { view.apply() }

  final class Surface: NSView {
    private let cornerRadius: CGFloat
    private let glass: NSHostingView<WindowGlass>
    private var updates: (any NSObjectProtocol)?

    init(cornerRadius: CGFloat) {
      self.cornerRadius = cornerRadius
      glass = NSHostingView(rootView: WindowGlass(cornerRadius: cornerRadius))
      super.init(frame: .zero)
      glass.autoresizingMask = [.width, .height]
      // It's as large as the window, and has no say in that.
      glass.sizingOptions = []
    }

    required init?(coder: NSCoder) { fatalError("Made in code only") }

    override func viewWillMove(toWindow new: NSWindow?) {
      super.viewWillMove(toWindow: new)
      if let updates { NotificationCenter.default.removeObserver(updates) }
      // The system puts its own layer into a sheet only once it's shown, so it's looked for with every update of the window.
      updates = new.map { window in
        NotificationCenter.default.addObserver(forName: NSWindow.didUpdateNotification, object: window, queue: .main) { [weak self] _ in
          MainActor.assumeIsolated { self?.apply() }
        }
      }
      if new == nil { glass.removeFromSuperview() }
    }

    override func viewDidMoveToWindow() {
      super.viewDidMoveToWindow()
      apply()
    }

    func apply() {
      guard let window, let content = window.contentView, let frame = content.superview else { return }
      if window.isOpaque { window.isOpaque = false }
      if window.backgroundColor != .clear { window.backgroundColor = .clear }
      for case let layer as NSVisualEffectView in frame.subviews where !layer.isHidden { layer.isHidden = true }
      guard glass.superview !== frame else { return }
      glass.frame = frame.bounds
      frame.addSubview(glass, positioned: .below, relativeTo: content)
    }
  }
}

extension Color {
  static var canvas: Color { Color(nsColor: .canvas) }
  /// Glass panels in Light Mode: white with a hint of the canvas's blue.
  fileprivate static let lightGlass = Color(red: 0.973, green: 0.980, blue: 0.992)
  fileprivate static let lightShadow = Color(red: 0.1, green: 0.15, blue: 0.25)
}

/// Surfaces that sit on the canvas. In Light Mode they're white with a fine edge and a soft shadow, so
/// they're clearly raised. In Dark Mode they're the plain system glass and fills. Glass follows the
/// tint chosen in System Settings in both.
extension View {
  /// A floating Liquid Glass panel or bar.
  func raisedGlass(in shape: some Shape, isInteractive: Bool = false) -> some View {
    modifier(RaisedGlass(shape: shape, glass: isInteractive ? .regular.interactive() : .regular))
  }

  /// A card with content in it. `darkOpacity` is how strong its fill is in Dark Mode.
  func card(cornerRadius: CGFloat, darkOpacity: Double) -> some View {
    modifier(CardBackground(shape: RoundedRectangle(cornerRadius: cornerRadius), darkOpacity: darkOpacity))
  }
}

private struct RaisedGlass<S: Shape>: ViewModifier {
  let shape: S
  let glass: Glass
  @Environment(\.colorScheme) private var colorScheme
  @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
  /// Clear enough at the lowest setting to see content pass beneath, and nearly solid at the highest.
  private var lightFill: Double {
    reduceTransparency ? 1 : 0.55 + 0.4 * SystemGlass.shared.tint
  }

  func body(content: Content) -> some View {
    let isLight = colorScheme == .light
    content
      // A fill rather than a glass tint, which turns grey whenever the window isn't in front.
      .background { if isLight { shape.fill(Color.lightGlass.opacity(lightFill)) } }
      .glassEffect(glass, in: shape)
      .overlay { if isLight { shape.stroke(.black.opacity(0.09), lineWidth: 1).allowsHitTesting(false) } }
      .shadow(color: isLight ? Color.lightShadow.opacity(0.10) : .clear, radius: 9, y: 3)
  }
}

private struct CardBackground<S: Shape>: ViewModifier {
  let shape: S
  let darkOpacity: Double
  @Environment(\.colorScheme) private var colorScheme

  func body(content: Content) -> some View {
    if colorScheme == .light {
      content.background {
        shape.fill(.white)
          .shadow(color: .lightShadow.opacity(0.08), radius: 7, y: 2)
          .overlay { shape.stroke(.black.opacity(0.07), lineWidth: 1) }
      }
    } else {
      content.background(.quaternary.opacity(darkOpacity), in: shape)
    }
  }
}

/// How strongly macOS tints Liquid Glass, as chosen in System Settings › Appearance. System glass
/// follows it by itself, so this is only for the fill beneath it in Light Mode.
@Observable
@MainActor
private final class SystemGlass {
  static let shared = SystemGlass()
  private static let key = "NSGlassTintAmount"

  /// From 0, the clearest, to 1.
  private(set) var tint = 0.0
  @ObservationIgnored private var observers: [any NSObjectProtocol] = []

  private init() {
    refresh()
    // Changes arrive as they're made, or at the latest when the person comes back from System Settings.
    for name in [UserDefaults.didChangeNotification, NSApplication.didBecomeActiveNotification] {
      observers.append(
        NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
          MainActor.assumeIsolated { self?.refresh() }
        })
    }
  }

  private func refresh() {
    let value = min(max(UserDefaults.standard.double(forKey: Self.key), 0), 1)
    if value != tint { tint = value }
  }
}
