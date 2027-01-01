import NetworkRoute
import SwiftUI
import TorrentEngine

/// The route on the Privacy page: which way Swirl's traffic goes, the VPN, the proxy, exceptions, less to recognize,
/// what waits or is off now, and the Test.
struct RouteSections: View {
  @Environment(AppSettings.self) private var settings
  @Environment(RouteStore.self) private var route

  var body: some View {
    @Bindable var settings = settings
    let rules = settings.route
    let overview = route.overview
    Section {
      Toggle("Only through the VPN", isOn: Binding { settings.route.isOnlyVPN } set: { settings.route.isOnlyVPN = $0 })
      Picker("Everything goes", selection: everything) {
        ForEach(RouteWay.allCases) { Text($0.name).tag($0) }
      }
      if case .interface(let picked) = rules.everything {
        InterfacePicker(picked: picked, interfaces: overview.interfaces) { settings.route.everything = .interface($0) }
      }
      if !rules.kindsOutsideVPN.isEmpty {
        Label("Outside the VPN: \(rules.kindsOutsideVPN.map(\.name).formatted(.list(type: .and)))", systemImage: "exclamationmark.triangle.fill")
          .foregroundStyle(.orange)
      }
      NavigationLink("Each kind of traffic") { RouteKindsPage() }
    } header: {
      Text("Route")
    } footer: {
      Text("Swirl’s traffic only goes the way you choose here. While that way isn’t there, such as the VPN, everything waits for it and never goes another way.")
    }
    RouteStatusSection()
    if rules.isOnlyVPN || rules.everything == .vpn || rules.kinds.values.contains(.vpn) || rules.proxy?.network == .vpn || rules.vpn != nil {
      Section {
        VPNRows()
      } header: {
        Text("VPN")
      } footer: {
        Text("iOS doesn’t say which network is a VPN. Swirl takes the tunnel that has an address beyond this device, and asks you when several could be it. Where it can’t be sure, it waits.")
      }
    }
    if rules.usesProxy || rules.proxy != nil {
      Section {
        ProxyRows()
      } header: {
        Text("Proxy")
      } footer: {
        Text("A proxy hides your address from peers and trackers, but not from the proxy itself, and it doesn’t make you anonymous. Swirl never goes around it: what can’t go through it is off.")
      }
    }
    Section {
      ExceptionRows()
    } header: {
      Text("Exceptions")
    } footer: {
      Text("These always go directly, also while everything else takes the VPN or the proxy, unless their kind is off. Swirl compares names as they’re written and doesn’t look them up to find out.")
    }
    Section {
      Toggle("Less to recognize", isOn: $settings.lessToRecognize)
    } footer: {
      Text("Swirl leaves out its name and version, the port and Local Peer Discovery, and uses another ID for each torrent. Private torrents still say they’re Swirl, because their trackers only let known apps in. Neither this nor a proxy makes you anonymous: who you connect to still sees an address and what you share.")
    }
    .task { await route.followInterfaces() }
  }

  private var everything: Binding<RouteWay> {
    Binding {
      settings.route.everything.way
    } set: { way in
      switch way {
      case .direct: settings.route.everything = .direct
      case .vpn: settings.route.everything = .vpn
      case .off: settings.route.everything = .off
      case .proxy: settings.route.everything = .proxy
      case .interface:
        let found = route.overview.interfaces
        guard let pick = found.first(where: \.isDefault) ?? found.first else { return }
        settings.route.everything = .interface(InterfaceIdentity(pick))
      }
    }
  }
}

/// What goes which way now, what waits or is off and why, and the Test.
private struct RouteStatusSection: View {
  @Environment(RouteStore.self) private var route
  @Environment(TorrentStore.self) private var store

  var body: some View {
    let overview = route.overview
    // What the engine says beyond the groups, such as that the proxy doesn't carry UDP, once. The route is this device's, so
    // these are its engine's words, also while a server's numbers are shown.
    let lines = Set(overview.lines.map(\.summary))
    let problems = Array(Set(store.deviceStatistics.route.problems.map(\.message).filter { !lines.contains($0) })).sorted()
    Section {
      if let emergency = route.emergency {
        Label { Text(verbatim: "\(emergency) \(RouteStore.goesOn)") } icon: { Image(systemName: "exclamationmark.octagon.fill") }
          .foregroundStyle(.red)
      }
      ForEach(overview.lines) { line in
        LabeledContent(line.group.name) {
          Text(line.summary)
            .foregroundStyle(line.isWaiting ? Color.orange : line.isOff ? Color.secondary : Color.primary)
            .multilineTextAlignment(.trailing)
        }
      }
      ForEach(problems, id: \.self) { Label($0, systemImage: "info.circle").foregroundStyle(.secondary) }
      Button {
        route.test()
      } label: {
        HStack {
          Text("Test the way")
          Spacer()
          if route.isTesting { ProgressView() }
        }
      }
      .disabled(route.isTesting)
      if let report = route.report { ProbeRows(report: report) }
    } header: {
      Text("Now")
    } footer: {
      Text("The Test asks two servers outside Swirl, icanhazip.com and stun.cloudflare.com, where your traffic comes from. It only runs when you ask.")
    }
    .onDisappear { route.stopTest() }
  }
}

/// The Test's result.
private struct ProbeRows: View {
  let report: RouteProbe.Report

  var body: some View {
    if let problem = report.problem {
      Label(problem, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
    }
    if let delay = report.milliseconds { LabeledContent("Delay", value: "\(delay) ms") }
    if let address = report.address { LabeledContent("Address others see", value: address.description) }
    LabeledContent("UDP") {
      Text(report.udp.summary).foregroundStyle(report.udp.works ? Color.green : Color.orange).multilineTextAlignment(.trailing)
    }
  }
}

/// Which interface is the VPN, and a choice when that isn't clear.
private struct VPNRows: View {
  @Environment(AppSettings.self) private var settings
  @Environment(RouteStore.self) private var route

  var body: some View {
    let overview = route.overview
    LabeledContent("VPN") {
      switch overview.vpn {
      case .success(let found): Text(found.title).foregroundStyle(.green)
      case .failure(let why): Text(why.description).foregroundStyle(.orange).multilineTextAlignment(.trailing)
      }
    }
    if overview.candidates.count > 1 || settings.route.vpn != nil {
      Picker("Which one is the VPN", selection: Binding { settings.route.vpn?.name } set: { name in
        route.pickVPN(overview.candidates.first { $0.name == name })
      }) {
        Text("Find it automatically").tag(String?.none)
        ForEach(overview.candidates) { Text($0.title).tag(String?.some($0.name)) }
        if let picked = settings.route.vpn, !overview.candidates.contains(where: { $0.name == picked.name }) {
          Text("\(picked.name), not connected").tag(String?.some(picked.name))
        }
      }
    }
  }
}

/// One of this device's networks, also the one picked before while it isn't there.
private struct InterfacePicker: View {
  let picked: InterfaceIdentity
  let interfaces: [DeviceInterface]
  let choose: (InterfaceIdentity) -> Void

  var body: some View {
    Picker("Network", selection: Binding { picked.name } set: { name in
      if let found = interfaces.first(where: { $0.name == name }) { choose(InterfaceIdentity(found)) }
    }) {
      ForEach(interfaces) { Text($0.title).tag($0.name) }
      if !interfaces.contains(where: { $0.name == picked.name }) { Text("\(picked.name), not connected").tag(picked.name) }
    }
  }
}

/// The proxy that's set up, how Swirl reaches it, and the page to change it.
private struct ProxyRows: View {
  @Environment(AppSettings.self) private var settings
  @Environment(RouteStore.self) private var route

  var body: some View {
    if let proxy = settings.route.proxy {
      NavigationLink {
        ProxyPage()
      } label: {
        LabeledContent("Proxy") { Text(verbatim: "\(proxy.kind.name) \(RouteHost(proxy.host)?.authority(proxy.port) ?? proxy.host)") }
      }
      if !proxy.username.isEmpty {
        LabeledContent("Sign-in") {
          route.hasPassword ? Text("\(proxy.username), password saved") : Text("\(proxy.username), no password")
        }
      }
      if route.passwordProblem != nil {
        Label("The saved password can’t be opened on this device. Enter it again.", systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
      }
      ForEach(proxy.problems, id: \.self) { Label($0.description, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange) }
      Picker("Reach the proxy", selection: reach) {
        Text(NetworkChoice.automatic.title).tag(RouteWay.direct)
        Text(NetworkChoice.vpn.title).tag(RouteWay.vpn)
        if case .interface(let identity) = proxy.network { Text(NetworkChoice.interface(identity).title).tag(RouteWay.interface) }
      }
    } else {
      NavigationLink("Set Up a Proxy") { ProxyPage() }
    }
  }

  private var reach: Binding<RouteWay> {
    Binding {
      switch settings.route.proxy?.network {
      case .vpn?: .vpn
      case .interface?: .interface
      default: .direct
      }
    } set: { way in
      switch way {
      case .vpn: settings.route.proxy?.network = .vpn
      case .direct: settings.route.proxy?.network = .automatic
      default: break
      }
    }
  }
}

/// Destinations that always go directly, such as a NAS at home.
private struct ExceptionRows: View {
  @Environment(AppSettings.self) private var settings
  @State private var text = ""
  @State private var problem: String?

  var body: some View {
    Toggle("Devices on my local network", isOn: Binding { settings.route.allowsLocalNetwork } set: { settings.route.allowsLocalNetwork = $0 })
    ForEach(settings.route.exceptions.filter { $0 != .localNetwork }, id: \.self) { exception in
      Text(verbatim: exception.description)
        .swipeActions { Button("Remove", role: .destructive) { remove(exception) } }
        .accessibilityAction(named: "Remove") { remove(exception) }
    }
    HStack {
      TextField("Add an exception", text: $text, prompt: Text(verbatim: "nas.local, 192.168.1.0/24"))
        .textInputAutocapitalization(.never)
        .autocorrectionDisabled()
        .keyboardType(.URL)
        .onSubmit(add)
      Button("Add", action: add).disabled(text.trimmingCharacters(in: .whitespaces).isEmpty)
    }
    if let problem { Text(problem).foregroundStyle(.orange) }
  }

  private func remove(_ exception: RouteException) { settings.route.exceptions.removeAll { $0 == exception } }

  private func add() {
    problem = settings.route.addException(text)?.description
    if problem == nil { text = "" }
  }
}

/// Another way for some kinds of traffic than for everything, which is what Advanced is for. A shown server's page uses it too,
/// on the server's copy of the settings (ServerRoutePage.swift).
struct RouteKindsPage: View {
  @Environment(AppSettings.self) private var settings

  var body: some View {
    Form {
      ForEach(TrafficGroup.allCases) { group in
        Section(group.name) {
          ForEach(group.kinds) { kind in
            Picker(kind.name, selection: Binding { settings.route.kinds[kind] } set: { settings.route.kinds[kind] = $0 }) {
              Text("Like everything").tag(RouteChoice?.none)
              ForEach([RouteChoice.direct, .vpn, .proxy, .off], id: \.self) { Text($0.title).tag(RouteChoice?.some($0)) }
              if let choice = settings.route.kinds[kind], choice.way == .interface { Text(choice.title).tag(RouteChoice?.some(choice)) }
            }
          }
        }
      }
      Section {
      } footer: {
        Text("Nothing can connect to Swirl through a proxy, and Local Peer Discovery and port forwarding only work on the local network, so they’re off then. Swirl says so where it matters.")
      }
    }
    .navigationTitle("Each Kind of Traffic")
    .navigationBarTitleDisplayMode(.inline)
  }
}

/// The proxy's details. The password goes straight into the encrypted store and is never shown again.
private struct ProxyPage: View {
  @Environment(AppSettings.self) private var settings
  @Environment(RouteStore.self) private var route
  @Environment(\.dismiss) private var dismiss
  @State private var kind: ProxyServer.Kind = .socks5
  @State private var host = ""
  @State private var port = ""
  @State private var username = ""
  @State private var password = ""
  @State private var newID = UUID()
  @State private var problem: String?
  @State private var isSaving = false

  var body: some View {
    let server = made
    let existing = settings.route.proxy
    Form {
      Section {
        Picker("Kind", selection: $kind) { ForEach(ProxyServer.Kind.allCases, id: \.self) { Text($0.name).tag($0) } }
        TextField("Address", text: $host, prompt: Text(verbatim: "proxy.example.com"))
          .textInputAutocapitalization(.never)
          .autocorrectionDisabled()
          .keyboardType(.URL)
        TextField("Port", text: $port, prompt: Text(verbatim: String(kind.usualPort)))
          .keyboardType(.numberPad)
        TextField("Name", text: $username, prompt: Text("Optional"))
          .textInputAutocapitalization(.never)
          .autocorrectionDisabled()
          .textContentType(.username)
        SecureField("Password", text: $password, prompt: route.hasPassword && existing?.id == server.id ? Text("Saved") : Text("Optional"))
          .textContentType(.password)
      } footer: {
        VStack(alignment: .leading, spacing: 4) {
          ForEach(server.problems, id: \.self) { Text($0.description).foregroundStyle(.orange) }
          if let problem { Text(problem).foregroundStyle(.red) }
          Text("The password is kept in Swirl’s encrypted store on this device, never in the settings.")
        }
      }
      if existing != nil {
        Section { Button("Remove Proxy", role: .destructive) { save(nil) } }
      }
    }
    .navigationTitle("Proxy")
    .navigationBarTitleDisplayMode(.inline)
    .toolbar {
      ToolbarItem(placement: .confirmationAction) {
        Button("Save") { save(server) }.disabled(!server.problems.isEmpty || isSaving)
      }
    }
    .onAppear {
      guard let existing else { return }
      kind = existing.kind
      host = existing.host
      port = String(existing.port)
      username = existing.username
    }
  }

  /// What's typed, as a proxy. The same proxy keeps its ID, and with it its saved password; another server gets a new one, so
  /// that the password of the one before is never sent to it.
  private var made: ProxyServer {
    let existing = settings.route.proxy
    let address = host.trimmingCharacters(in: .whitespaces)
    let typed = port.trimmingCharacters(in: .whitespaces)
    let number = typed.isEmpty ? kind.usualPort : UInt16(typed) ?? 0
    let id = existing.flatMap { $0.host == address && $0.kind == kind ? $0.id : nil } ?? newID
    return ProxyServer(
      id: id, kind: kind, host: address, port: number, username: username.trimmingCharacters(in: .whitespaces), password: password,
      network: existing?.network ?? .automatic)
  }

  private func save(_ server: ProxyServer?) {
    isSaving = true
    // Without a name there's no sign-in, and nothing to keep. Without a new password, the saved one stays.
    let secret: String? = server.map { $0.username.isEmpty ? "" : (password.isEmpty ? nil : password) } ?? nil
    Task {
      defer { isSaving = false }
      do {
        try await route.setProxy(server, password: secret)
        password = ""
        dismiss()
      } catch {
        problem = error.localizedDescription
      }
    }
  }
}
