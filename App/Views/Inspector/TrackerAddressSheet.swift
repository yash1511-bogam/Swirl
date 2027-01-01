import SwiftUI
import TorrentEngine

/// Gives one tracker another address in every transfer that has it, such as when a tracker moved. A login stays unless the
/// new address has one of its own.
struct TrackerAddressSheet: View {
  @Environment(TorrentStore.self) private var store
  @Environment(\.dismiss) private var dismiss
  let tracker: TrackerStatus
  @State private var address = ""
  @State private var changed: Int?
  @State private var isChanging = false
  @State private var problem: String?

  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      Text("Change Tracker Address")
        .font(.headline)
      Text(tracker.url)
        .font(.callout.monospaced())
        .foregroundStyle(.secondary)
        .textSelection(.enabled)
        .lineLimit(2)
      TextField("New address", text: $address, prompt: Text(verbatim: "udp://tracker.example.org:1337/announce"))
        .textFieldStyle(.roundedBorder)
        .onSubmit(change)
        .disabled(changed != nil)
      Text("Every transfer with this tracker gets the new address. Its login stays unless the new address has one.")
        .font(.caption)
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
      if let problem { ProblemLabel(text: problem) }
      if let changed {
        Text("Transfers changed: \(changed)")
          .font(.callout)
      }
      HStack {
        Spacer()
        if changed == nil {
          Button("Cancel", role: .cancel) { dismiss() }
            .keyboardShortcut(.cancelAction)
          Button("Change in All Transfers", action: change)
            .keyboardShortcut(.defaultAction)
            .disabled(!isValid || isChanging)
        } else {
          Button("Done") { dismiss() }
            .keyboardShortcut(.defaultAction)
        }
      }
    }
    .padding(20)
    .frame(width: 440)
    .onAppear { address = tracker.url }
  }

  private var trimmed: String { address.trimmingCharacters(in: .whitespacesAndNewlines) }
  private var isValid: Bool { store.allowsShown("trackers.replace") && TrackerURL.isSupported(trimmed) && trimmed != tracker.url }

  private func change() {
    guard isValid, !isChanging else { return }
    isChanging = true
    problem = nil
    Task {
      do { changed = try await store.replaceTracker(tracker.url, with: trimmed) } catch { problem = error.localizedDescription }
      isChanging = false
    }
  }
}
