import AppKit
import QuartzCore
import TorrentEngine

/// The app's hold on its library, from its start until the process ends, which lets go of it by itself (LibraryHandOver).
@MainActor
enum AppLibrary {
  /// Kept until the process ends: dropping it would let go of the library.
  private static var held: LibraryHandOver.AppClaim?

  /// Takes the library before anything reads it. While Swirl's background part saves and gives it back, a small window says so.
  static func take() {
    var panel: HandOverPanel?
    let opening: LibraryHandOver.Opening
    do {
      opening = try LibraryHandOver.claimForApp(
        in: AppFolder.library, ask: { BackgroundWork.askToHandOver() },
        waiting: { stage in
          let shown = panel ?? HandOverPanel()
          panel = shown
          shown.show(stage)
        })
    } catch {
      // The library's folder takes no file, as on a full or damaged disk. The background part can't lock it either, so it
      // doesn't run, and the app opens to say what's wrong.
      BackgroundWork.logger.error("Couldn't lock the library: \(error.kindForLog, privacy: .public)")
      return
    }
    panel?.close()
    switch opening {
    case .ready(let claim): held = claim
    case .anotherApp(let note):
      // A second copy of Swirl: the first one comes forward instead.
      bringForward(note?.process)
      exit(0)
    case .busy:
      HandOverPanel.cantOpen()
      exit(1)
    }
  }

  /// Brings another copy of Swirl forward, before this one ends.
  private static func bringForward(_ process: Int32?) {
    guard let process, let url = NSRunningApplication(processIdentifier: process)?.bundleURL else { return }
    let done = DispatchSemaphore(value: 0)
    NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration()) { _, _ in done.signal() }
    _ = done.wait(timeout: .now() + 3)
  }
}

/// What the app shows while Swirl's background part gives the library back. Its own windows need the library, so this is a
/// small AppKit window from before SwiftUI starts. The main thread waits meanwhile, so the window is drawn at once, and the
/// spinner turns on a thread of its own.
@MainActor
final class HandOverPanel {
  private let panel: NSPanel
  private let message: NSTextField
  private let spinner = NSProgressIndicator()

  init() {
    let app = NSApplication.shared
    let title = NSTextField(labelWithString: String(localized: "Opening Swirl…"))
    title.font = .boldSystemFont(ofSize: NSFont.systemFontSize)
    message = NSTextField(wrappingLabelWithString: "")
    message.textColor = .secondaryLabelColor
    message.preferredMaxLayoutWidth = 260
    spinner.style = .spinning
    spinner.controlSize = .small
    spinner.isIndeterminate = true
    spinner.isDisplayedWhenStopped = false
    spinner.usesThreadedAnimation = true
    // The words say it all.
    spinner.setAccessibilityElement(false)
    let icon = NSImageView(image: app.applicationIconImage)
    icon.setAccessibilityElement(false)
    icon.translatesAutoresizingMaskIntoConstraints = false
    NSLayoutConstraint.activate([icon.widthAnchor.constraint(equalToConstant: 48), icon.heightAnchor.constraint(equalToConstant: 48)])
    let words = NSStackView(views: [title, message])
    words.orientation = .vertical
    words.alignment = .leading
    words.spacing = 4
    let row = NSStackView(views: [icon, words, spinner])
    row.orientation = .horizontal
    row.alignment = .centerY
    row.spacing = 14
    row.edgeInsets = NSEdgeInsets(top: 20, left: 20, bottom: 20, right: 24)
    panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 400, height: 100), styleMask: [.titled], backing: .buffered, defer: false)
    panel.title = "Swirl"
    panel.backgroundColor = .clear
    // Liquid Glass like Swirl's other windows. AppKit's own, since this shows while the main thread waits.
    let glass = NSGlassEffectView()
    glass.contentView = row
    glass.cornerRadius = 0
    glass.tintColor = NSColor.sheet.withAlphaComponent(0.7)
    panel.contentView = glass
    panel.isOpaque = false
    panel.level = .floating
    panel.isReleasedWhenClosed = false
    panel.hidesOnDeactivate = false
  }

  func show(_ stage: LibraryHandOver.Waiting) {
    message.stringValue = Self.words(for: stage)
    if let content = (panel.contentView as? NSGlassEffectView)?.contentView { panel.setContentSize(content.fittingSize) }
    if !panel.isVisible {
      panel.center()
      panel.orderFrontRegardless()
      if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion { spinner.startAnimation(nil) }
    }
    panel.contentView?.layoutSubtreeIfNeeded()
    panel.displayIfNeeded()
    CATransaction.flush()
    // The main thread can't answer VoiceOver while it waits, so the words go to it at once.
    NSAccessibility.post(
      element: panel, notification: .announcementRequested,
      userInfo: [.announcement: message.stringValue, .priority: NSAccessibilityPriorityLevel.high.rawValue])
  }

  func close() {
    spinner.stopAnimation(nil)
    panel.orderOut(nil)
  }

  private static func words(for stage: LibraryHandOver.Waiting) -> String {
    switch stage {
    case .handingOver: String(localized: "Swirl is getting its transfers back from the background. This takes a few seconds.")
    case .ending: String(localized: "Swirl in the background didn’t answer, so it’s being stopped.")
    }
  }

  /// The library stayed busy, which only another copy of Swirl can do.
  static func cantOpen() {
    _ = NSApplication.shared
    let alert = NSAlert()
    alert.alertStyle = .warning
    alert.messageText = String(localized: "Swirl Can’t Open Its Library")
    alert.informativeText = String(localized: "Another copy of Swirl is still using it. Quit that copy, then open Swirl again.")
    _ = alert.runModal()
  }
}
