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
    NavigationStack {
      Form {
        Section {
          Text(tracker.url).font(.callout.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
          TextField("New address", text: $address, prompt: Text(verbatim: "udp://tracker.example.org:1337/announce"), axis: .vertical)
            .keyboardType(.URL)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .disabled(changed != nil)
        } footer: {
          Text("Every transfer with this tracker gets the new address. Its login stays unless the new address has one.")
        }
        if let problem { Section { NoticeLabel(text: problem, symbol: "xmark.octagon.fill", tint: .red) } }
        if let changed {
          Section { Text("Transfers changed: \(changed)") }
        }
      }
      .navigationTitle("Change Tracker Address")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        if changed == nil {
          ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
          ToolbarItem(placement: .confirmationAction) {
            Button("Change in All Transfers", action: change).disabled(!isValid || isChanging)
          }
        } else {
          ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
        }
      }
    }
    .presentationDetents([.medium, .large])
    .onAppear { address = tracker.url }
  }

  private var trimmed: String { address.trimmingCharacters(in: .whitespacesAndNewlines) }
  private var isValid: Bool { store.allowsShown("trackers.replace") && TrackerURL.isSupported(trimmed) && trimmed != tracker.url }

  private func change() {
    guard isValid, !isChanging else { return }
    isChanging = true
    problem = nil
    Task {
      do {
        let count = try await store.replaceTracker(tracker.url, with: trimmed)
        Haptics.play(count > 0 ? .success : .failure)
        changed = count
      } catch {
        Haptics.play(.failure)
        problem = error.localizedDescription
      }
      isChanging = false
    }
  }
}
