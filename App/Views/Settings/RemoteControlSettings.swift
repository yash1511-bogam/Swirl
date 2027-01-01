import CoreImage.CIFilterBuiltins
import RemoteKit
import SwiftUI

/// Settings › Remote Control: whether paired devices may control this Mac, who can reach it, pairing, and the devices with
/// their rights. The server itself is `RemoteControl`, which the background part runs the same way.
struct RemoteControlSettings: View {
  @State private var isPairing = false
  @State private var asksAboutAnywhere = false
  /// Whether the port that was typed last is one that can't be used, so it was left as it was.
  @State private var portIsOutOfRange = false
  @State private var removing: RemoteDevice?
  private var remote: RemoteControl { .shared }

  var body: some View {
    SettingsForm {
      CardSection {
        Toggle("Let paired devices control this Mac", isOn: Binding { remote.isOn } set: { remote.setOn($0) })
        if remote.isOn { LabeledContent("Status") { status } }
      } header: {
        Text("Remote Control")
      } footer: {
        VStack(alignment: .leading, spacing: 4) {
          Text(
            "Swirl on your iPhone, iPad or another Mac can then see and control the transfers here, while this Mac is on. Everything between them is encrypted, and only devices you paired get in."
          )
          Text("While “Keep working in the background” is on, they reach Swirl even when it’s closed.")
        }
        .foregroundStyle(.secondary)
      }
      if remote.isOn {
        connections
        devices
      }
    }
    .appSheet(isPresented: $isPairing) { PairingSheet() }
    .confirmationDialog("Allow Connections from Anywhere?", isPresented: $asksAboutAnywhere) {
      Button("Allow from Anywhere", role: .destructive) { remote.setReach(.anywhere) }
      Button("Cancel", role: .cancel) {}
    } message: {
      Text(
        "Anyone on the internet who finds this Mac’s port, such as through a port forwarded by your router, can then try to connect. Only pairing and the keys protect Swirl. Tailscale or a VPN of your own is safer."
      )
    }
    .confirmationDialog(
      "Remove “\(removing?.name ?? "")”?", isPresented: Binding { removing != nil } set: { if !$0 { removing = nil } }, presenting: removing
    ) { device in
      Button("Remove", role: .destructive) { remote.remove(device.id) }
      Button("Cancel", role: .cancel) {}
    } message: { _ in
      Text("It’s disconnected at once, and it can’t connect again until you pair it again.")
    }
    // When devices were last used changes without the list changing.
    .task(id: remote.status) {
      while !Task.isCancelled {
        await remote.refresh()
        try? await Task.sleep(for: .seconds(30))
      }
    }
  }

  @ViewBuilder private var status: some View {
    switch remote.status {
    case .off: Text("Off")
    case .starting: Text("Starting…")
    case .listening:
      if remote.addresses.isEmpty {
        Text("Waiting for a network")
      } else {
        Text("Listening on \(remote.addresses.map(\.description).formatted(.list(type: .and)))").textSelection(.enabled)
      }
    case .failed(let message):
      Label(message, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
    case .waiting(let message):
      Label(message, systemImage: "pause.circle").foregroundStyle(.secondary)
    }
  }

  private var connections: some View {
    CardSection {
      Picker("Who can connect", selection: Binding { remote.reach } set: { choose($0) }) {
        ForEach(RemoteReach.allCases, id: \.self) { Text($0.title).tag($0) }
      }
      LabeledContent("Port") {
        TextField("Port", value: Binding { remote.port } set: { setPort($0) }, format: .number.grouping(.never))
          .labelsHidden()
          .frame(width: 80)
      }
    } header: {
      Text("Connections")
    } footer: {
      VStack(alignment: .leading, spacing: 4) {
        if portIsOutOfRange {
          Label("Choose a port from 1024 to 65535.", systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
        }
        Text(remote.reach.advice).foregroundStyle(.secondary)
      }
    }
  }

  private var devices: some View {
    CardSection {
      if remote.devices.isEmpty {
        Text("No devices are paired yet.").foregroundStyle(.secondary)
      }
      ForEach(remote.devices) { device in
        DeviceRow(device: device, isConnected: remote.connected.contains(device.id)) { removing = device }
      }
      Button("Pair a Device…") { isPairing = true }
        .disabled(remote.status != .listening)
    } header: {
      Text("Paired Devices")
    } footer: {
      if let problem = remote.listProblem {
        Label(problem.words, systemImage: "exclamationmark.triangle").foregroundStyle(.secondary)
      }
    }
  }

  /// Only a port that a program may listen on is taken: ports below 1024 need more rights than Swirl has.
  private func setPort(_ port: Int) {
    portIsOutOfRange = !(1_024...65_535).contains(port)
    if !portIsOutOfRange { remote.setPort(port) }
  }

  /// Anywhere is asked about first.
  private func choose(_ reach: RemoteReach) {
    if reach == .anywhere { asksAboutAnywhere = true } else { remote.setReach(reach) }
  }
}

private struct DeviceRow: View {
  let device: RemoteDevice
  let isConnected: Bool
  let remove: () -> Void
  private var remote: RemoteControl { .shared }

  var body: some View {
    HStack(alignment: .firstTextBaseline, spacing: 12) {
      VStack(alignment: .leading, spacing: 2) {
        Text(device.name).font(.headline)
        Text([device.system, device.app].filter { !$0.isEmpty }.joined(separator: " · ")).foregroundStyle(.secondary)
        if isConnected {
          Label("Connected", systemImage: "circle.fill").foregroundStyle(.green).labelStyle(.titleAndIcon).imageScale(.small)
        } else {
          Text("Last used \(device.lastUsed, format: .relative(presentation: .named))").foregroundStyle(.secondary)
        }
      }
      Spacer()
      Picker("Rights", selection: Binding { device.rights } set: { remote.setRights($0, for: device.id) }) {
        ForEach(RemoteRight.allCases, id: \.self) { Text($0.title).tag($0) }
      }
      .labelsHidden()
      .fixedSize()
      .accessibilityLabel(Text("Rights of \(device.name)"))
      Button("Remove", action: remove)
        .accessibilityLabel(Text("Remove \(device.name)"))
    }
    .accessibilityElement(children: .contain)
  }
}

/// The QR code and the typed code of one chance to pair, which work for five minutes and only once.
private struct PairingSheet: View {
  @Environment(\.dismiss) private var dismiss
  @State private var rights = RemoteRight.control
  /// Whether a code was shown, to tell an expired one from one that's still coming.
  @State private var hadCode = false
  private var remote: RemoteControl { .shared }

  var body: some View {
    VStack(spacing: 16) {
      Text("Pair a Device").font(.title2.bold())
      if let device = remote.newlyPaired {
        Label("Paired with \(device.name).", systemImage: "checkmark.circle.fill")
          .font(.title3)
          .foregroundStyle(.green)
        Text("You can change what it may do in the list of paired devices.").foregroundStyle(.secondary)
      } else if let invitation = remote.invitation {
        code(invitation)
      } else if hadCode {
        Text("The code expired.").font(.title3)
        Button("Make a New Code") { remote.openPairing(rights: rights) }
      } else {
        ProgressView().controlSize(.large)
      }
      if remote.newlyPaired == nil {
        Picker("The new device may", selection: $rights) {
          ForEach(RemoteRight.allCases, id: \.self) { Text($0.title).tag($0) }
        }
        Text(rights.explanation).font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
      }
      HStack {
        Spacer()
        if remote.newlyPaired == nil {
          Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
        } else {
          Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
        }
      }
    }
    .padding(24)
    .frame(width: 440)
    .fixedSize(horizontal: false, vertical: true)
    .onAppear { remote.openPairing(rights: rights) }
    .onDisappear { remote.closePairing() }
    // Other rights need another code.
    .onChange(of: rights) { remote.openPairing(rights: rights) }
    .onChange(of: remote.invitation) { if remote.invitation != nil { hadCode = true } }
  }

  private func code(_ invitation: PairingInvitation) -> some View {
    VStack(spacing: 12) {
      QRCode(text: invitation.link.text)
        .frame(width: 240, height: 240)
        .accessibilityLabel("QR code for pairing")
      Text("Scan this code with the camera of your iPhone or iPad. On a device without a camera, type the code in Swirl.")
        .multilineTextAlignment(.center)
        .fixedSize(horizontal: false, vertical: true)
      Text(invitation.shownCode)
        .font(.system(.largeTitle, design: .monospaced).weight(.semibold))
        .textSelection(.enabled)
        .accessibilityLabel(invitation.code.map(String.init).joined(separator: " "))
      TimelineView(.periodic(from: .now, by: 1)) { context in
        let left = max(0, Int(invitation.expires.timeIntervalSince(context.date).rounded(.up)))
        Text("Works for \(Duration.seconds(left).formatted(.time(pattern: .minuteSecond)))").foregroundStyle(.secondary).monospacedDigit()
      }
    }
  }
}

/// A QR code from CoreImage, drawn without smoothing on white, with the quiet zone that cameras need.
private struct QRCode: View {
  let text: String

  var body: some View {
    if let image = Self.image(text) {
      Image(nsImage: image)
        .interpolation(.none)
        .resizable()
        .scaledToFit()
        .padding(16)
        .background(.white, in: RoundedRectangle(cornerRadius: 8))
    }
  }

  private static func image(_ text: String) -> NSImage? {
    let filter = CIFilter.qrCodeGenerator()
    filter.message = Data(text.utf8)
    filter.correctionLevel = "M"
    guard let output = filter.outputImage else { return nil }
    let scaled = output.transformed(by: CGAffineTransform(scaleX: 10, y: 10))
    guard let picture = CIContext().createCGImage(scaled, from: scaled.extent) else { return nil }
    return NSImage(cgImage: picture, size: NSSize(width: scaled.extent.width, height: scaled.extent.height))
  }
}

extension RemoteReach {
  var title: String {
    switch self {
    case .homeNetwork: String(localized: "Home network only")
    case .homeAndVPN: String(localized: "Home network and Tailscale")
    case .anywhere: String(localized: "Anywhere")
    }
  }

  /// What reaching further means, and the safe way to do it (Docs/REMOTE.md).
  var advice: String {
    switch self {
    case .homeNetwork:
      String(
        localized:
          "To use this Mac from outside your home, Tailscale or a VPN of your own is safest: nothing is open to the internet then. Install Tailscale on this Mac and on your devices, and choose “Home network and Tailscale”."
      )
    case .homeAndVPN: String(localized: "Devices in your Tailscale network can connect from anywhere, too. Nobody else can reach those addresses.")
    case .anywhere:
      String(localized: "Anyone on the internet who finds this Mac’s port can try to connect. Only pairing and the keys protect Swirl. Tailscale or a VPN of your own is safer.")
    }
  }
}

extension RemoteRight {
  var title: String {
    switch self {
    case .look: String(localized: "See only")
    case .add: String(localized: "See and add")
    case .control: String(localized: "Control transfers")
    case .manage: String(localized: "Manage everything")
    }
  }

  var explanation: String {
    switch self {
    case .look: String(localized: "Sees the transfers, downloads, feeds and settings.")
    case .add: String(localized: "Also adds torrents, links, feed items and videos.")
    case .control: String(localized: "Also pauses, removes, renames, moves and plays them.")
    case .manage: String(localized: "Also changes settings, deletes files and manages the paired devices.")
    }
  }
}

extension RemoteStoreError {
  var words: String {
    switch self {
    case .unreadable: String(localized: "The list of paired devices couldn’t be read, so it starts empty. Pair your devices again.")
    case .newer: String(localized: "A newer version of Swirl keeps the paired devices. Update Swirl to use them here.")
    }
  }
}
