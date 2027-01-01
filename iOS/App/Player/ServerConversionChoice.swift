import SwiftUI

/// The quality a paired server converts a file to while it plays, and the button that starts it (ServerMirror+Converting.swift),
/// where iOS can't play the file as it is.
struct ServerConversionChoice: View {
  @Bindable var conversion: ServerConversion
  let convert: (ServerQuality) -> Void

  var body: some View {
    VStack(spacing: 12) {
      Picker("Quality", selection: $conversion.choice) {
        ForEach(conversion.qualities) { Text($0.title).tag(Optional($0)) }
      }
      .pickerStyle(.menu)
      .tint(.white)
      Button("Convert and Play") { if let choice = conversion.choice { convert(choice) } }
        .buttonStyle(.borderedProminent)
        .disabled(conversion.choice == nil || conversion.isStarting)
    }
  }
}

/// The server's qualities in the player's menu, with the file as it is first, for a slow or mobile network.
struct ServerQualityPicker: View {
  let conversion: ServerConversion
  let choose: @MainActor (ServerQuality?) -> Void

  var body: some View {
    Picker("Quality", systemImage: "dial.medium", selection: Binding(get: { conversion.playing?.quality }, set: { choose($0) })) {
      Text("Original").tag(ServerQuality?.none)
      ForEach(conversion.qualities) { Text($0.title).tag(Optional($0)) }
    }
    .pickerStyle(.menu)
  }
}
