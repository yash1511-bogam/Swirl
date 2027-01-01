import SwiftUI

/// How many peers each transfer uploads to at once, on the Connection page: Automatic opens more slots than the set
/// number while the line has room for them; otherwise that number is the most (UploadSlots.swift in the engine).
struct UploadSlotsSection: View {
  @Environment(AppSettings.self) private var settings

  var body: some View {
    @Bindable var settings = settings
    CardSection {
      Toggle("Automatic upload slots", isOn: $settings.uploadSlotsAutomatic)
      Stepper("Upload slots per transfer: \(settings.uploadSlots)", value: $settings.uploadSlots, in: 1...50)
    } header: {
      Text("Upload Slots")
    } footer: {
      VStack(alignment: .leading, spacing: 4) {
        if settings.uploadSlotsAutomatic {
          Text(
            "Swirl opens more slots than this, up to four times as many and no more than 50, while your internet connection has room for faster uploads. Slots that don’t make uploads faster close again, and a slow connection gets fewer."
          )
          Text("On mobile data, and while your device saves data, there are never more than this.")
        } else {
          Text("Each transfer uploads to at most this many peers at once, and to fewer on a slow internet connection.")
        }
      }
      .foregroundStyle(.secondary)
    }
  }
}
