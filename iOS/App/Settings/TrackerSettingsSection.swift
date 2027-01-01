import SwiftUI
import TorrentEngine

/// Trackers on the Advanced page: numbers for paused transfers, and extra trackers for new public transfers, from a
/// list of one's own and one that's fetched from an address every day.
struct TrackerSettingsSection: View {
  @Environment(AppSettings.self) private var settings
  @Environment(TorrentStore.self) private var store
  @State private var text = ""
  @State private var address = ""
  @State private var list = ExtraTrackerList()
  @State private var isUpdating = false

  var body: some View {
    @Bindable var settings = settings
    Section {
      Toggle("Ask trackers about paused transfers", isOn: $settings.trackers.asksAboutStopped)
      Toggle("Add extra trackers to new transfers", isOn: $settings.trackers.addsExtraTrackers)
      if settings.trackers.addsExtraTrackers {
        TextField("Extra trackers", text: $text, prompt: Text("One address on each line."), axis: .vertical)
          .lineLimit(3...8)
          .font(.body.monospaced())
          .keyboardType(.URL)
          .textInputAutocapitalization(.never)
          .autocorrectionDisabled()
          // What's typed counts once typing pauses, so that half an address doesn't count.
          .task(id: text) {
            guard (try? await Task.sleep(for: .milliseconds(700))) != nil, text != settings.extraTrackersText else { return }
            settings.extraTrackersText = text
          }
        TextField("Update the list from", text: $address, prompt: Text(verbatim: "https://example.org/trackers.txt"))
          .keyboardType(.URL)
          .textContentType(.URL)
          .textInputAutocapitalization(.never)
          .autocorrectionDisabled()
          .submitLabel(.done)
          .onSubmit(update)
        // A shown server fetches its list itself, when this device may ask it to.
        Button(action: update) {
          HStack {
            Text("Update Now")
            Spacer()
            if isUpdating { ProgressView() }
          }
        }
        .disabled(address.trimmingCharacters(in: .whitespaces).isEmpty || isUpdating || !store.canUpdateExtraTrackers(from: newAddress))
        if let status {
          Text(status)
            .font(.footnote)
            .foregroundStyle(list.problem == nil ? AnyShapeStyle(.secondary) : AnyShapeStyle(.red))
        }
      }
    } header: {
      Text("Trackers")
    } footer: {
      Text(
        "Trackers say how many share a paused transfer, and learn that you still have it. Never on mobile data. Extra trackers go to new public transfers only, and to a magnet link once it’s known to be public."
      )
    }
    .task(id: store.remote?.id) {
      text = settings.extraTrackersText
      address = settings.trackers.listAddress
      list = await store.extraTrackerList()
    }
    .onDisappear {
      if text != settings.extraTrackersText { settings.extraTrackersText = text }
    }
  }

  /// How the list from the address did, if there's one.
  private var status: String? {
    guard !settings.trackers.listAddress.isEmpty else { return nil }
    if let problem = list.problem { return problem }
    guard let updated = list.updated else { return nil }
    return String(localized: "Trackers from the list: \(list.trackers.count) · updated \(updated.formatted(.relative(presentation: .named)))")
  }

  /// What's typed, when it isn't the list's address yet.
  private var newAddress: String? {
    let trimmed = address.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed == settings.trackers.listAddress ? nil : trimmed
  }

  private func update() {
    let new = newAddress
    if let new { settings.trackers.listAddress = new }
    guard !(new ?? settings.trackers.listAddress).isEmpty, store.canUpdateExtraTrackers(from: new) else { return }
    isUpdating = true
    Task {
      if let loaded = await store.updateExtraTrackers(from: new) { list = loaded }
      isUpdating = false
    }
  }
}
