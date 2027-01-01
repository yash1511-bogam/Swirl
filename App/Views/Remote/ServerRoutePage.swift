import NetworkRoute
import RemoteModel
import SwiftUI
import TorrentEngine

/// The shown server's route on the Privacy page: which way its traffic goes, its VPN and proxy, its exceptions, and
/// the Test, which runs there. The rules are its settings, which the copy sends with `settings.set`; what needs the server to
/// decide, such as which of its networks is meant, goes by the route's own methods. This device's own route also takes remote
/// control to the server, so it stays as it is and is changed while this device is shown. The proxy's password is typed and
/// sent, and never shown: the page only says whether one is saved there.
struct ServerRouteSections: View {
  let mirror: ServerMirror
  @State private var editsProxy = false
  @State private var showsKinds = false
  @State private var exception = ""
  @State private var problem: String?
  @State private var isAdding = false

  private var pages: ServerMirrorPages { mirror.pages }

  var body: some View {
    let settings = mirror.settings
    let rules = settings.route
    let route = pages.route
    let canChange = pages.canChangeSettings
    PageSection {
      ServerOnlyNote(
        text: String(localized: "The route of “\(pages.name)”. This device’s own route, which also takes remote control to the server, is changed while this device is shown."))
      Group {
        Toggle("Only through the VPN", isOn: Binding { settings.route.isOnlyVPN } set: { settings.route.isOnlyVPN = $0 })
        Picker("Everything goes", selection: everything) {
          ForEach(RouteWay.allCases) { Text($0.name).tag($0) }
        }
        if case .interface(let picked) = rules.everything {
          Picker("Network", selection: Binding { picked.name } set: { pages.useInterface($0) }) {
            ForEach(route?.interfaces ?? []) { Text($0.title).tag($0.name) }
            if route?.interfaces.contains(where: { $0.name == picked.name }) != true { Text("\(picked.name), not connected").tag(picked.name) }
          }
          .disabled(!pages.may("route.useInterface"))
        }
      }
      .disabled(!canChange)
      if !rules.kindsOutsideVPN.isEmpty {
        Label("Outside the VPN: \(rules.kindsOutsideVPN.map(\.name).formatted(.list(type: .and)))", systemImage: "exclamationmark.triangle.fill")
          .foregroundStyle(.orange)
      }
      kindsRow
    } header: {
      Text("Route")
    } footer: {
      Text("Its traffic only goes the way chosen here. While that way isn’t there, such as the VPN, everything waits for it and never goes another way.")
        .foregroundStyle(.secondary)
    }
    statusSection(route)
    if rules.isOnlyVPN || rules.everything == .vpn || rules.kinds.values.contains(.vpn) || rules.proxy?.network == .vpn || rules.vpn != nil {
      vpnSection(rules, route)
    }
    if rules.usesProxy || rules.proxy != nil {
      proxySection(rules, route)
    }
    exceptionSection(rules, canChange: canChange)
    PageSection {
      Toggle("Less to recognize", isOn: Binding { settings.lessToRecognize } set: { settings.lessToRecognize = $0 })
        .disabled(!canChange)
    } footer: {
      Text("Swirl leaves out its name and version, the port and Local Peer Discovery, and uses another ID for each torrent. Private torrents still say they’re Swirl, because their trackers only let known apps in. Neither this nor a proxy makes you anonymous: who you connect to still sees an address and what you share.")
        .foregroundStyle(.secondary)
    }
    // On a section of one row: modifiers of a whole section would run for each of its rows.
    .sheet(isPresented: $editsProxy) { ServerProxyForm(pages: pages, existing: mirror.settings.route.proxy) }
  }

  // MARK: Parts

  /// Another way for some kinds of traffic: the page of this device's own, on the server's copy of the settings.
  @ViewBuilder private var kindsRow: some View {
    #if os(macOS)
    LabeledContent("Each kind of traffic") {
      Button("Choose…") { showsKinds = true }
        .disabled(!pages.canChangeSettings)
    }
    .appSheet(isPresented: $showsKinds) { RouteKindsForm().environment(mirror.settings) }
    #else
    NavigationLink("Each kind of traffic") { RouteKindsPage().environment(mirror.settings) }
      .disabled(!pages.canChangeSettings)
    #endif
  }

  private func statusSection(_ route: RemoteStates.Route?) -> some View {
    PageSection {
      if let route {
        if let emergency = route.emergency {
          Label(emergency, systemImage: "exclamationmark.octagon.fill").foregroundStyle(.red)
        }
        ForEach(route.lines) { line in
          LabeledContent(line.name) {
            Text(line.summary)
              .foregroundStyle(line.isWaiting ? Color.orange : line.isOff ? Color.secondary : Color.primary)
              .multilineTextAlignment(.trailing)
          }
        }
        if let waiting = route.waiting {
          Label(waiting, systemImage: "clock").foregroundStyle(.orange)
        }
        LabeledContent {
          if route.isTesting {
            ProgressView().controlSize(.small)
          } else {
            Button("Test") { pages.testRoute() }
              .disabled(!pages.may("route.test"))
          }
        } label: {
          Text("Test the way")
        }
        .onDisappear { pages.stopTestingRoute() }
        if let report = route.report {
          if let problem = report.problem { ProblemLabel(text: problem, isWarning: true) }
          if let delay = report.delay { LabeledContent("Delay", value: "\(delay) ms") }
          if let address = report.address { LabeledContent("Address others see", value: address) }
          if !report.udp.isEmpty {
            LabeledContent("UDP") {
              Text(report.udp).foregroundStyle(report.udpWorks ? Color.green : Color.orange).multilineTextAlignment(.trailing)
            }
          }
        }
      } else {
        Text("“\(pages.name)” doesn’t say how its traffic goes. Update Swirl on the server to see it here.")
          .foregroundStyle(.secondary)
      }
    } header: {
      Text("Now")
    } footer: {
      Text("The Test runs on the server. It asks two servers outside Swirl, icanhazip.com and stun.cloudflare.com, where the server’s traffic comes from, and only when you ask.")
        .foregroundStyle(.secondary)
    }
  }

  private func vpnSection(_ rules: RouteRules, _ route: RemoteStates.Route?) -> some View {
    let candidates = route?.candidates ?? []
    return PageSection {
      LabeledContent("VPN") {
        if let vpn = route?.vpn {
          Text(vpn.title).foregroundStyle(.green)
        } else if let why = route?.vpnProblem {
          Text(why).foregroundStyle(.orange).multilineTextAlignment(.trailing)
        }
      }
      if candidates.count > 1 || rules.vpn != nil {
        Picker("Which one is the VPN", selection: Binding { rules.vpn?.name } set: { pages.pickVPN($0) }) {
          Text("Find it automatically").tag(String?.none)
          ForEach(candidates) { Text($0.title).tag(String?.some($0.name)) }
          if let picked = rules.vpn, !candidates.contains(where: { $0.name == picked.name }) {
            Text("\(picked.name), not connected").tag(String?.some(picked.name))
          }
        }
        .disabled(!pages.may("route.pickVPN"))
      }
    } header: {
      Text("VPN")
    } footer: {
      Text("The server finds its VPN by itself, and asks when several networks could be it.").foregroundStyle(.secondary)
    }
  }

  private func proxySection(_ rules: RouteRules, _ route: RemoteStates.Route?) -> some View {
    let mayChange = pages.may("route.setProxy")
    return PageSection {
      if let proxy = rules.proxy {
        LabeledContent("Proxy") {
          HStack {
            Text(verbatim: "\(proxy.kind.name) \(RouteHost(proxy.host)?.authority(proxy.port) ?? proxy.host)")
            Button("Edit…") { editsProxy = true }.disabled(!mayChange)
          }
        }
        if !proxy.username.isEmpty {
          LabeledContent("Sign-in") {
            route?.hasSavedLogin == true ? Text("\(proxy.username), password saved") : Text("\(proxy.username), no password")
          }
        }
        if route?.loginUnreadable == true {
          ProblemLabel(text: String(localized: "The saved password can’t be opened on “\(pages.name)”. Enter it again."), isWarning: true)
        }
        ForEach(route?.proxyProblems ?? [], id: \.self) { ProblemLabel(text: $0, isWarning: true) }
        Picker("Reach the proxy", selection: reach) {
          Text(NetworkChoice.automatic.title).tag(RouteWay.direct)
          Text(NetworkChoice.vpn.title).tag(RouteWay.vpn)
          if case .interface(let identity) = proxy.network { Text(NetworkChoice.interface(identity).title).tag(RouteWay.interface) }
        }
        .disabled(!pages.canChangeSettings)
      } else {
        LabeledContent("Proxy") {
          Button("Set Up…") { editsProxy = true }.disabled(!mayChange)
        }
      }
    } header: {
      Text("Proxy")
    } footer: {
      Text("The password goes into the server’s encrypted store. It’s never shown again, here or there.").foregroundStyle(.secondary)
    }
  }

  private func exceptionSection(_ rules: RouteRules, canChange: Bool) -> some View {
    let settings = mirror.settings
    return PageSection {
      Toggle("Devices on my local network", isOn: Binding { settings.route.allowsLocalNetwork } set: { settings.route.allowsLocalNetwork = $0 })
        .disabled(!canChange)
      ForEach(rules.exceptions.filter { $0 != .localNetwork }, id: \.self) { exception in
        LabeledContent(exception.description) {
          Button("Remove", systemImage: "minus.circle") { settings.route.exceptions.removeAll { $0 == exception } }
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
            .accessibilityLabel(Text("Remove \(exception.description)"))
            .disabled(!canChange)
        }
      }
      HStack {
        TextField("Add an exception", text: $exception, prompt: Text(verbatim: "nas.local, 192.168.1.0/24"))
          .autocorrectionDisabled()
          .onSubmit(addException)
        Button("Add", action: addException)
          .disabled(exception.trimmingCharacters(in: .whitespaces).isEmpty || isAdding || !pages.may("route.addException"))
      }
      if let problem { ProblemLabel(text: problem, isWarning: true) }
    } header: {
      Text("Exceptions")
    } footer: {
      Text("These always go directly, also while everything else takes the VPN or the proxy, unless their kind is off. Swirl compares names as they’re written and doesn’t look them up to find out.")
        .foregroundStyle(.secondary)
    }
  }

  // MARK: Changes

  private var everything: Binding<RouteWay> {
    Binding {
      mirror.settings.route.everything.way
    } set: { way in
      let settings = mirror.settings
      switch way {
      case .direct: settings.route.everything = .direct
      case .vpn: settings.route.everything = .vpn
      case .off: settings.route.everything = .off
      case .proxy:
        settings.route.everything = .proxy
        if settings.route.proxy == nil { editsProxy = true }
      case .interface:
        // The server remembers its network by more than its name, which only it can read.
        guard let pick = pages.route?.interfaces.first(where: { !$0.isVPN }) ?? pages.route?.interfaces.first else { return }
        pages.useInterface(pick.name)
      }
    }
  }

  private var reach: Binding<RouteWay> {
    Binding {
      switch mirror.settings.route.proxy?.network {
      case .vpn?: .vpn
      case .interface?: .interface
      default: .direct
      }
    } set: { way in
      switch way {
      case .vpn: mirror.settings.route.proxy?.network = .vpn
      case .direct: mirror.settings.route.proxy?.network = .automatic
      default: break
      }
    }
  }

  private func addException() {
    let text = exception.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !text.isEmpty, !isAdding else { return }
    // Checked here first, with this device's words, and then by the server, which may know better.
    var check = mirror.settings.route
    if let problem = check.addException(text) {
      self.problem = problem.description
      return
    }
    isAdding = true
    problem = nil
    Task {
      defer { isAdding = false }
      do {
        try await pages.addException(text)
        exception = ""
      } catch {
        problem = error.localizedDescription
      }
    }
  }
}

/// The shown server's proxy. The password goes there once and is never shown again; leaving it empty keeps the saved one.
struct ServerProxyForm: View {
  let pages: ServerMirrorPages
  let existing: ProxyServer?
  @Environment(\.dismiss) private var dismiss
  @State private var kind: ProxyServer.Kind = .socks5
  @State private var host = ""
  @State private var port = ""
  @State private var username = ""
  @State private var password = ""
  @State private var newID = UUID()
  @State private var problem: String?
  @State private var isSaving = false
  @State private var isRemoving = false

  var body: some View {
    let server = made
    ServerSheet(title: String(localized: "Proxy of “\(pages.name)”")) {
      Section {
        Picker("Kind", selection: $kind) { ForEach(ProxyServer.Kind.allCases, id: \.self) { Text($0.name).tag($0) } }
        TextField("Address", text: $host, prompt: Text(verbatim: "proxy.example.com"))
          .autocorrectionDisabled()
        TextField("Port", text: $port, prompt: Text(verbatim: String(kind.usualPort)))
        TextField("Name", text: $username, prompt: Text("Optional"))
          .autocorrectionDisabled()
        SecureField("Password", text: $password, prompt: pages.route?.hasSavedLogin == true && existing?.id == server.id ? Text("Saved") : Text("Optional"))
      } footer: {
        VStack(alignment: .leading, spacing: 4) {
          ForEach(server.problems, id: \.self) { Text($0.description).foregroundStyle(.orange) }
          if let problem { Text(problem).foregroundStyle(.red) }
          Text("The password goes into the server’s encrypted store. It’s never shown again, here or there.").foregroundStyle(.secondary)
        }
      }
      if existing != nil {
        Section {
          Button("Remove Proxy", role: .destructive) { save(nil) }
            .disabled(isSaving)
        }
      }
    } actions: {
      Button("Save") { save(server) }
        .keyboardShortcut(.defaultAction)
        .disabled(!server.problems.isEmpty || isSaving)
    }
    .onAppear {
      guard let existing else { return }
      kind = existing.kind
      host = existing.host
      port = String(existing.port)
      username = existing.username
    }
  }

  /// What's typed, as a proxy. The same proxy keeps its ID, and with it its saved password; another one gets a new ID, so that
  /// the server never sends it the password of the one before.
  private var made: ProxyServer {
    let address = host.trimmingCharacters(in: .whitespaces)
    let typed = port.trimmingCharacters(in: .whitespaces)
    let number = typed.isEmpty ? kind.usualPort : UInt16(typed) ?? 0
    let id = existing.flatMap { $0.host == address && $0.kind == kind ? $0.id : nil } ?? newID
    return ProxyServer(
      id: id, kind: kind, host: address, port: number, username: username.trimmingCharacters(in: .whitespaces), password: "",
      network: existing?.network ?? .automatic)
  }

  private func save(_ server: ProxyServer?) {
    isSaving = true
    // Without a name there's no sign-in, and nothing to keep there. Without a new password, the saved one stays.
    let secret: String? = server.map { $0.username.isEmpty ? "" : (password.isEmpty ? nil : password) } ?? nil
    Task {
      defer { isSaving = false }
      do {
        try await pages.setProxy(server, password: secret)
        password = ""
        dismiss()
      } catch {
        problem = error.localizedDescription
      }
    }
  }
}
