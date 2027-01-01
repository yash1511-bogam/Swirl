import RemoteKit
import RemoteModel
import SwiftUI

/// The devices paired with the server that's shown, for a device that may manage it: when each was last used, its
/// rights, and Remove, which ends its connections there at once. Their keys never leave the server.
struct ServerDevicesSheet: View {
  @Environment(\.dismiss) private var dismiss
  let link: ServerLink
  @State private var devices: [RemoteStates.Device]?
  @State private var problem: String?
  @State private var removing: RemoteStates.Device?

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      Text("Devices Paired with “\(link.name)”").font(.headline).accessibilityAddTraits(.isHeader).padding(14)
      Divider()
      Group {
        if let devices, !devices.isEmpty {
          List(devices) { device in
            ServerDeviceRow(device: device, setRights: { setRights($0, of: device) }, remove: { removing = device })
          }
          .scrollContentBackground(.hidden)
        } else if let problem {
          ContentUnavailableView("Couldn’t List the Devices", systemImage: "exclamationmark.triangle", description: Text(problem))
        } else if devices != nil {
          ContentUnavailableView("No Paired Devices", systemImage: "laptopcomputer.and.iphone")
        } else {
          ProgressView().accessibilityLabel(Text("Asking the server"))
        }
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity)
      Divider()
      HStack {
        Text("A removed device can’t control the server any more until it’s paired again.")
          .font(.caption)
          .foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
        Spacer()
        Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
      }
      .padding(14)
    }
    .frame(width: 580, height: 440)
    // When each was last used changes while the sheet is open.
    .task {
      while !Task.isCancelled {
        await load()
        guard (try? await Task.sleep(for: .seconds(10))) != nil else { return }
      }
    }
    .confirmationDialog(
      "Remove “\(removing?.name ?? "")”?", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }), presenting: removing
    ) { device in
      Button("Remove", role: .destructive) { remove(device) }
      Button("Cancel", role: .cancel) {}
    } message: { _ in
      Text("Its connections to the server end at once.")
    }
  }

  private func load() async {
    do {
      devices = try RemoteStates.devices(try await link.call("remote.devices")).values
      problem = nil
    } catch {
      problem = error.localizedDescription
    }
  }

  /// Shown at once, and as the server has it again if it refuses.
  private func setRights(_ rights: RemoteRight, of device: RemoteStates.Device) {
    guard rights != device.rights, let index = devices?.firstIndex(where: { $0.id == device.id }) else { return }
    devices?[index].rights = rights
    Task {
      do {
        try await link.call("remote.setRights", ["id": .string(device.id.uuidString), "rights": .string(rights.rawValue)])
      } catch {
        link.report(error)
      }
      await load()
    }
  }

  private func remove(_ device: RemoteStates.Device) {
    devices?.removeAll { $0.id == device.id }
    Task {
      do {
        try await link.call("remote.removeDevice", ["id": .string(device.id.uuidString)])
      } catch {
        link.report(error)
      }
      await load()
    }
  }
}

private struct ServerDeviceRow: View {
  let device: RemoteStates.Device
  let setRights: (RemoteRight) -> Void
  let remove: () -> Void

  var body: some View {
    HStack(alignment: .firstTextBaseline, spacing: 12) {
      VStack(alignment: .leading, spacing: 2) {
        Text(device.name.isEmpty ? String(localized: "Unknown Device") : device.name).font(.headline)
        let about = [device.system, device.app].filter { !$0.isEmpty }.joined(separator: " · ")
        if !about.isEmpty { Text(about).foregroundStyle(.secondary) }
        if device.isConnected {
          Label("Connected", systemImage: "circle.fill").foregroundStyle(.green).labelStyle(.titleAndIcon).imageScale(.small)
        } else if let lastUsed = device.lastUsed {
          Text("Last used \(lastUsed, format: .relative(presentation: .named))").foregroundStyle(.secondary)
        }
      }
      Spacer()
      if device.isThis {
        // Taking away its own right to manage would lock this Mac out of this list.
        Text("This Mac").foregroundStyle(.secondary)
      } else {
        Picker("Rights", selection: Binding { device.rights } set: { setRights($0) }) {
          ForEach(RemoteRight.allCases, id: \.self) { Text($0.title).tag($0) }
        }
        .labelsHidden()
        .fixedSize()
        .accessibilityLabel(Text("Rights of \(device.name)"))
        Button("Remove", action: remove)
          .accessibilityLabel(Text("Remove \(device.name)"))
      }
    }
    .padding(.vertical, 4)
    .accessibilityElement(children: .contain)
  }
}
