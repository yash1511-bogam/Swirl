import AppKit
import SwiftUI
import WidgetKit

/// Photographs the Mac's widgets for the Mac App Store: their own views from the widget extension, in the sizes macOS gives them, with the
/// same samples as the other pictures. Nothing is added to the desktop of whoever runs it.
private let samples = SharedTransferState(
  downloadRate: 34_100_000, uploadRate: 4_100_000, activeCount: 6, downloadingCount: 4, seedingCount: 2, queuedCount: 1, pausedCount: 2, completedCount: 3,
  totalCount: 9, overallProgress: 0.48, alternativeSpeeds: false, sessionDownloaded: 38_400_000_000, sessionUploaded: 9_800_000_000, appIsRunning: true,
  transfers: [
    .init(id: "a", name: "Ubuntu 26.04 LTS Desktop (arm64)", progress: 0.724, downloadRate: 18_400_000, uploadRate: 1_200_000, eta: 96, activity: "downloading", isPaused: false, isComplete: false),
    .init(id: "b", name: "Blender Studio – Open Movie Collection", progress: 0.413, downloadRate: 6_300_000, uploadRate: 410_000, eta: 2_031, activity: "downloading", isPaused: false, isComplete: false),
    .init(id: "c", name: "Fedora Workstation 44 Live", progress: 1, downloadRate: 0, uploadRate: 2_100_000, eta: nil, activity: "seeding", isPaused: false, isComplete: true),
    .init(id: "d", name: "Big Buck Bunny (4K, 60 fps)", progress: 0.182, downloadRate: 0, uploadRate: 0, eta: nil, activity: "paused", isPaused: true, isComplete: false),
  ],
  recentlyCompleted: [
    .init(id: "e", name: "Debian 13 netinst", progress: 1, downloadRate: 0, uploadRate: 0, eta: nil, activity: "seeding", isPaused: false, isComplete: true)
  ])

private struct Desktop: View {
  var body: some View {
    HStack(alignment: .top, spacing: 20) {
      widget(364, 382) { LargeTransfersView(state: samples) }
      VStack(alignment: .leading, spacing: 20) {
        widget(364, 181) { MediumTransfersView(state: samples) }
        widget(181, 181) { SmallTransfersView(state: samples) }
      }
    }
    .environment(\.colorScheme, .dark)
    .environment(\.controlActiveState, .key)
  }

  private func widget(_ width: CGFloat, _ height: CGFloat, @ViewBuilder _ content: () -> some View) -> some View {
    content()
      .padding(16)
      .frame(width: width, height: height)
      .background(Color(nsColor: NSColor(white: 0.118, alpha: 1)))
      .clipShape(.rect(cornerRadius: 22, style: .continuous))
  }
}

/// Widgets always look active. A window only does while it's in front.
private final class ActiveWindow: NSWindow {
  override var isKeyWindow: Bool { true }
  override var isMainWindow: Bool { true }
  @objc(_hasActiveAppearance) func hasActiveAppearance() -> Bool { true }
  @objc(_hasKeyAppearance) func hasKeyAppearance() -> Bool { true }
  @objc(_hasMainAppearance) func hasMainAppearance() -> Bool { true }
  @objc(_hasActiveControls) func hasActiveControls() -> Bool { true }
}

@main
struct MacWidgets {
  @MainActor static func main() async throws {
    let app = NSApplication.shared
    app.setActivationPolicy(.prohibited)
    app.appearance = NSAppearance(named: .darkAqua)
    let view = NSHostingView(rootView: Desktop()), size = view.fittingSize, scale: CGFloat = 3
    let window = ActiveWindow(contentRect: NSRect(origin: NSPoint(x: -4000, y: -4000), size: size), styleMask: .borderless, backing: .buffered, defer: false)
    window.isOpaque = false
    window.backgroundColor = .clear
    window.contentView = view
    window.orderBack(nil)
    try await Task.sleep(for: .seconds(1.5))
    guard let picture = NSBitmapImageRep(
      bitmapDataPlanes: nil, pixelsWide: Int(size.width * scale), pixelsHigh: Int(size.height * scale), bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
      colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)?.retagging(with: .sRGB)
    else { throw CocoaError(.fileWriteUnknown) }
    picture.size = size
    view.cacheDisplay(in: view.bounds, to: picture)
    try picture.representation(using: .png, properties: [:])?.write(to: URL(filePath: CommandLine.arguments[1]))
    print("widgets \(picture.pixelsWide) \(picture.pixelsHigh)")
  }
}
