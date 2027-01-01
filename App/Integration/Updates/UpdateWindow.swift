import AppKit
import SwiftUI

/// The small window about a new version: looks for one, says what's new, shows how far it is, and asks before it's installed.
@MainActor
final class UpdateWindow: NSObject, NSWindowDelegate {
  private unowned let updates: UpdateController
  private var window: NSWindow?

  init(updates: UpdateController) { self.updates = updates }

  var isOpen: Bool { window?.isVisible == true }

  func show() {
    let window = window ?? make()
    self.window = window
    if !window.isVisible {
      window.setContentSize(window.contentView?.fittingSize ?? window.frame.size)
      // In the middle of Swirl's own window, if there's one to see.
      if let main = NSApp.windows.first(where: { $0.isVisible && $0.identifier?.rawValue.hasPrefix("main") == true })?.frame {
        window.setFrameOrigin(NSPoint(x: (main.midX - window.frame.width / 2).rounded(), y: (main.midY - window.frame.height / 2 + main.height * 0.08).rounded()))
      } else {
        window.center()
      }
    }
    window.makeKeyAndOrderFront(nil)
  }

  func close() { window?.orderOut(nil) }

  func windowShouldClose(_ sender: NSWindow) -> Bool {
    // The same as Later.
    updates.closeWindow()
    return false
  }

  private func make() -> NSWindow {
    let host = NSHostingController(rootView: UpdateView().environment(updates).background(GlassWindow(cornerRadius: 0)))
    host.sizingOptions = .preferredContentSize
    let window = NSWindow(contentViewController: host)
    window.styleMask = [.titled, .closable, .fullSizeContentView]
    window.titlebarAppearsTransparent = true
    window.titleVisibility = .hidden
    window.title = String(localized: "Software Update")
    window.identifier = NSUserInterfaceItemIdentifier("update")
    window.isReleasedWhenClosed = false
    window.isMovableByWindowBackground = true
    window.tabbingMode = .disallowed
    window.delegate = self
    return window
  }
}

private struct UpdateView: View {
  @Environment(UpdateController.self) private var updates

  var body: some View {
    HStack(alignment: .top, spacing: 18) {
      Image(nsImage: NSApp.applicationIconImage)
        .resizable()
        .frame(width: 64, height: 64)
        .accessibilityHidden(true)
      VStack(alignment: .leading, spacing: 0) {
        content
      }
      .frame(maxWidth: .infinity, alignment: .leading)
    }
    .padding(EdgeInsets(top: 30, leading: 24, bottom: 20, trailing: 22))
    .frame(width: 470)
    .fixedSize(horizontal: false, vertical: true)
  }

  @ViewBuilder private var content: some View {
    if let answer = updates.answer {
      switch answer {
      case .checking:
        heading(Text("Checking for updates…"))
        ProgressView().progressViewStyle(.linear).padding(.top, 12)
        buttons { Button("Cancel", role: .cancel, action: updates.closeWindow).keyboardShortcut(.cancelAction) }
      case .current:
        heading(Text("You’re Up to Date"), detail: Text("Swirl \(updates.installedVersion) is the latest version."))
        buttons { Button("OK", action: updates.closeWindow).keyboardShortcut(.defaultAction) }
      case .failed(let title, let message):
        heading(Text(verbatim: title), detail: Text(verbatim: message))
        buttons {
          Button("Close", role: .cancel, action: updates.closeWindow).keyboardShortcut(.cancelAction)
          Button("Try Again", action: updates.tryAgain).keyboardShortcut(.defaultAction)
        }
      }
    } else if let update = updates.available {
      about(update)
    }
  }

  @ViewBuilder private func about(_ update: UpdateController.AvailableUpdate) -> some View {
    switch update.stage {
    case .found:
      heading(
        Text("Swirl \(update.version) Is Available"), detail: Text("You have version \(updates.installedVersion). Your transfers and settings stay as they are."))
      if let notes = update.notes, !notes.isEmpty { ReleaseNotes(text: notes).padding(.top, 14) }
      // Why it's downloaded in the browser this time.
      if let heldBack = updates.heldBack {
        Text(heldBack).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true).padding(.top, 10)
      }
      buttons {
        if updates.usesSparkle {
          Button("Skip This Version", action: updates.skip)
          Spacer()
        }
        Button("Later", role: .cancel, action: updates.closeWindow).keyboardShortcut(.cancelAction)
        Button(updates.usesSparkle ? "Update Now" : "Download Update", action: updates.update).keyboardShortcut(.defaultAction)
      }
    case .downloading, .preparing, .installing:
      heading(Text(verbatim: update.title), detail: Text("Version \(update.version)"))
      UpdateBar(update: update).padding(.top, 12)
      buttons {
        if case .downloading = update.stage { Button("Cancel Download", action: updates.stopDownload) }
        Spacer()
        if update.stage != .installing { Button("Hide", action: updates.closeWindow).keyboardShortcut(.defaultAction) }
      }
    case .ready:
      heading(
        Text("Swirl \(update.version) Is Ready to Install"),
        detail: Text("Swirl closes, installs the new version and opens again. Your transfers carry on where they were."))
      Text("If you choose Later, it’s installed when you quit Swirl.")
        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true).padding(.top, 8)
      buttons {
        Button("Later", role: .cancel, action: updates.closeWindow).keyboardShortcut(.cancelAction)
        Button("Install and Restart", action: updates.update).keyboardShortcut(.defaultAction)
      }
    }
  }

  @ViewBuilder private func heading(_ title: Text, detail: Text? = nil) -> some View {
    title.font(.title3.weight(.semibold)).fixedSize(horizontal: false, vertical: true).accessibilityAddTraits(.isHeader)
    if let detail { detail.foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true).padding(.top, 5) }
  }

  private func buttons(@ViewBuilder _ content: () -> some View) -> some View {
    HStack(spacing: 10) {
      if !hasOwnSpacer { Spacer(minLength: 0) }
      content()
    }
    .padding(.top, 20)
  }

  /// Whether one of the buttons is at the other end.
  private var hasOwnSpacer: Bool {
    guard updates.answer == nil, let update = updates.available else { return false }
    return update.isMoving || (update.stage == .found && updates.usesSparkle)
  }
}

/// How far an update is, and how much of it has arrived.
struct UpdateBar: View {
  let update: UpdateController.AvailableUpdate

  var body: some View {
    VStack(alignment: .leading, spacing: 5) {
      // While nobody knows how much there is, it only moves.
      if let fraction = update.fraction { ProgressView(value: fraction).progressViewStyle(.linear) } else { ProgressView().progressViewStyle(.linear) }
      HStack(spacing: 8) {
        if let amount = update.amount { Text(amount) }
        Spacer(minLength: 0)
        if let fraction = update.fraction { Text(fraction, format: .percent.precision(.fractionLength(0))) }
      }
      .font(.caption)
      .monospacedDigit()
      .foregroundStyle(.secondary)
      .lineLimit(1)
    }
    .accessibilityElement(children: .combine)
  }
}

/// What's new, as it's written for the release: headings, lists and paragraphs.
private struct ReleaseNotes: View {
  let text: String

  var body: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 6) {
        ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
          let isPoint = line.hasPrefix("- ") || line.hasPrefix("* ")
          let words = (try? AttributedString(markdown: isPoint ? String(line.dropFirst(2)) : line)) ?? AttributedString(line)
          if isPoint {
            HStack(alignment: .firstTextBaseline, spacing: 7) {
              Text(verbatim: "•").foregroundStyle(.secondary)
              Text(words)
            }
          } else {
            Text(words).padding(.top, line.hasPrefix("**") ? 6 : 0)
          }
        }
      }
      .font(.callout)
      .textSelection(.enabled)
      .frame(maxWidth: .infinity, alignment: .leading)
      .padding(12)
    }
    .frame(height: 190)
    .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 10, style: .continuous))
  }

  private var lines: [String] {
    // Any line break, since notes typed on GitHub's page have "\r\n", which is one Character.
    text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces).trimmingPrefix(/#+\s*/) }.map(String.init).filter { !$0.isEmpty }
  }
}
