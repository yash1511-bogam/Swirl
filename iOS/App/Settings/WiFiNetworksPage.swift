import CoreLocation
import SwiftUI
import TorrentEngine

/// The Wi-Fi networks that transfers only run on, or never run on, by name (`RunConditions`). iOS tells an app the Wi-Fi's
/// name only while the app may know the location, so that's asked for here, once a name is chosen, and the page says what
/// happens without it.
struct WiFiNetworksPage: View {
  @Environment(AppSettings.self) private var settings
  @Environment(Conditions.self) private var conditions
  @State private var newOnly = ""
  @State private var newAvoided = ""

  var body: some View {
    let rules = settings.queue.conditions
    SettingsForm {
      networks(rules.onlyNetworks, \.onlyNetworks, text: $newOnly, title: "Only on These Networks", footer: "With none, transfers run on any Wi-Fi.")
      networks(rules.avoidedNetworks, \.avoidedNetworks, text: $newAvoided, title: "Never on These Networks", footer: nil)
      if !rules.onlyNetworks.isEmpty || !rules.avoidedNetworks.isEmpty { access }
    }
    .navigationTitle("Wi-Fi Networks")
  }

  private func networks(
    _ names: [String], _ list: WritableKeyPath<RunConditions, [String]>, text: Binding<String>, title: LocalizedStringKey, footer: LocalizedStringKey?
  ) -> some View {
    Section {
      ForEach(names, id: \.self) { Text(verbatim: $0) }
        .onDelete { settings.queue.conditions[keyPath: list].remove(atOffsets: $0) }
      HStack {
        TextField("Network name", text: text)
          .textInputAutocapitalization(.never)
          .autocorrectionDisabled()
          .submitLabel(.done)
          .onSubmit {
            add(text.wrappedValue, to: list)
            text.wrappedValue = ""
          }
        Button("Add") {
          add(text.wrappedValue, to: list)
          text.wrappedValue = ""
        }
        .disabled(DeviceState.networkName(text.wrappedValue).isEmpty)
      }
      if let current = conditions.wifiName, !names.contains(where: { Self.same($0, current) }) {
        Button("Add “\(current)”") { add(current, to: list) }
      }
    } header: {
      Text(title)
    } footer: {
      if let footer { Text(footer) }
    }
  }

  /// What iOS lets Swirl know, and what happens without it.
  @ViewBuilder private var access: some View {
    Section {
      switch conditions.networkNameAccess {
      case .notDetermined:
        Button("Allow Swirl to See the Wi-Fi’s Name") { conditions.requestNetworkNameAccess() }
      case .denied, .restricted:
        DeviceNote(text: "Location access is off for Swirl, so iOS doesn’t tell it the Wi-Fi’s name. Until you allow it, transfers wait while these rules are set.")
      default:
        if let name = conditions.wifiName {
          LabeledContent("Current Wi-Fi") { Text(verbatim: name) }
        } else if conditions.connection == .wifi {
          Text("iOS doesn’t tell Swirl the name of this Wi-Fi, so transfers wait while these rules are set.")
        }
      }
    } footer: {
      Text("iOS only tells an app the name of your Wi-Fi if the app may use your location. Swirl asks for it only for these rules, and doesn’t use your location for anything else.")
    }
  }

  /// Adds a name as the engine compares it: cut like the standard does, and once, whatever its capital letters.
  private func add(_ name: String, to list: WritableKeyPath<RunConditions, [String]>) {
    let name = DeviceState.networkName(name)
    var rules = settings.queue.conditions
    guard !name.isEmpty, !rules[keyPath: list].contains(where: { Self.same($0, name) }), rules[keyPath: list].count < RunConditions.maximumNetworks else { return }
    rules[keyPath: list].append(name)
    settings.queue.conditions = rules
    // Only now does it matter what the Wi-Fi is called, so only now is iOS asked.
    if conditions.networkNameAccess == .notDetermined { conditions.requestNetworkNameAccess() }
  }

  private static func same(_ a: String, _ b: String) -> Bool { a.compare(b, options: .caseInsensitive) == .orderedSame }
}
