#if DEBUG
import SwiftUI
import TorrentEngine
#if os(macOS)
import AppKit
#endif

/// Who's using how much of the memory for what's on its way, refreshed every second, with buttons that play the system's
/// warnings. It's in the developer tools of the Mac and the iPhone, and compiled out of releases, so its words aren't
/// translated.
struct MemoryPage: View {
  let session: TorrentSession
  @State private var report: MemoryReport?

  var body: some View {
    Form {
      if let report {
        Section {
          row("In use", "\(size(report.reserved)) of \(size(report.limit))")
          row("Most on this device", "\(size(report.ceiling)) (\(report.deviceClass.rawValue))")
          row("Highest so far", size(report.peak))
          row("Promised", size(report.promised))
          row("Waiting for room", "\(report.waiting)")
          row("System", report.pressure.name)
        }
        if !report.byUse.isEmpty {
          Section {
            ForEach(MemoryUse.allCases.filter { (report.byUse[$0] ?? 0) > 0 }, id: \.self) { use in row(use.rawValue, size(report.byUse[use] ?? 0)) }
          } header: {
            Text(verbatim: "By use")
          }
        }
        if !report.holders.isEmpty {
          Section {
            ForEach(report.holders) { holder in
              VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: holder.name).lineLimit(2)
                Text(verbatim: details(of: holder)).font(.caption).foregroundStyle(.secondary)
              }
              .accessibilityElement(children: .combine)
            }
          } header: {
            Text(verbatim: "By whom")
          }
        }
      }
      Section {
        Button { play(.warning) } label: { Text(verbatim: "Play a warning") }
        Button { play(.critical) } label: { Text(verbatim: "Play a serious warning") }
        Button { play(.normal) } label: { Text(verbatim: "Back to normal") }
        Button { session.memoryBudget.resetPeak() } label: { Text(verbatim: "Measure the highest again") }
      } footer: {
        Text(verbatim: "A warning halves what may be used, a serious one leaves a quarter, and it grows back slowly when it’s over.")
      }
    }
    .formStyle(.grouped)
    .navigationTitle(Text(verbatim: "Memory"))
    .task {
      while !Task.isCancelled {
        report = await session.memoryUsage()
        try? await Task.sleep(for: .seconds(1))
      }
    }
  }

  private func row(_ title: String, _ value: String) -> some View {
    LabeledContent {
      Text(verbatim: value).monospacedDigit()
    } label: {
      Text(verbatim: title)
    }
  }

  private func details(of holder: MemoryReport.Holder) -> String {
    let uses = MemoryUse.allCases.compactMap { use in holder.byUse[use].map { "\(use.rawValue) \(size($0))" } }
    let kind = holder.isTransfer ? "" : " · not a transfer"
    return "\(size(holder.reserved)) of \(size(holder.guaranteed)) promised\(kind)" + (uses.isEmpty ? "" : "\n" + uses.joined(separator: ", "))
  }

  private func size(_ bytes: Int) -> String { ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .memory) }

  private func play(_ level: MemoryBudget.Pressure) {
    let session = session
    Task { await session.memoryPressure(level) }
  }
}

#if os(macOS)
/// The page in a window of its own, from the Developer menu.
@MainActor
enum MemoryWindow {
  private static var window: NSWindow?

  static func show(_ session: TorrentSession) {
    if let window { return window.makeKeyAndOrderFront(nil) }
    let window = NSWindow(contentViewController: NSHostingController(rootView: MemoryPage(session: session).frame(minWidth: 420, minHeight: 480)))
    window.title = "Memory"
    window.isReleasedWhenClosed = false
    window.setContentSize(NSSize(width: 460, height: 640))
    self.window = window
    window.makeKeyAndOrderFront(nil)
  }
}
#endif
#endif
