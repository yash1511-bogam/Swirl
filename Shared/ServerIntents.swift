import AppIntents
import Foundation
import SwiftUI
import WidgetKit

// Widgets, controls and Shortcuts for paired servers. They run wherever the system chooses, often in the widget
// extension, which can't hold this device's key. So what a server is asked to do goes to the app: directly when the intent runs
// in the app's own process (Shortcuts, and on a phone every widget button and control, as a `LiveActivityIntent`), and otherwise
// through the shared folder to the app while it runs.

/// This device, or one of the paired servers, as widgets, controls and Shortcuts offer them.
struct TransferSourceEntity: AppEntity {
  static let typeDisplayRepresentation: TypeDisplayRepresentation = "Swirl"
  static let defaultQuery = TransferSourceQuery()

  /// "shown", "device", or the server's ID (SharedSource).
  var id: String
  var name: String
  var detail: String?

  var displayRepresentation: DisplayRepresentation {
    DisplayRepresentation(
      title: "\(name)", subtitle: detail.map { text -> LocalizedStringResource in "\(text)" },
      image: .init(systemName: id == "shown" ? "arrow.left.arrow.right" : id == "device" ? "laptopcomputer.and.iphone" : "server.rack"))
  }

  var source: SharedSource { SharedSource(id) }

  init(id: String, name: String, detail: String? = nil) {
    self.id = id
    self.name = name
    self.detail = detail
  }

  init(_ server: SharedServers.Server) {
    self.init(id: server.id, name: server.name, detail: server.rightsText)
  }

  static var shown: TransferSourceEntity {
    TransferSourceEntity(id: "shown", name: String(localized: "Shown in Swirl"), detail: String(localized: "This device, or the server that Swirl shows"))
  }

  static func device(in list: SharedServers?) -> TransferSourceEntity {
    TransferSourceEntity(id: "device", name: list.map(\.device).flatMap { $0.isEmpty ? nil : $0 } ?? String(localized: "This Device"))
  }
}

struct TransferSourceQuery: EntityQuery {
  func entities(for identifiers: [String]) async throws -> [TransferSourceEntity] {
    let all = Self.all(SharedServers.read())
    return identifiers.map { id in
      // A server that was removed stays chosen, so that the widget can say so instead of showing something else.
      all.first { $0.id == id } ?? TransferSourceEntity(id: id, name: String(localized: "Removed Server"))
    }
  }

  func suggestedEntities() async throws -> [TransferSourceEntity] { Self.all(SharedServers.read()) }

  func defaultResult() async -> TransferSourceEntity? { .shown }

  private static func all(_ list: SharedServers?) -> [TransferSourceEntity] {
    [.shown, .device(in: list)] + (list?.servers ?? []).map(TransferSourceEntity.init)
  }
}

/// What a widget shows: what Swirl shows, this device, or one of the paired servers.
struct TransfersSourceIntent: WidgetConfigurationIntent {
  static let title: LocalizedStringResource = "Transfers"
  static let description = IntentDescription("Choose whose transfers the widget shows.")

  @Parameter(title: "Show")
  var source: TransferSourceEntity?

  init() {}
  init(source: TransferSourceEntity?) { self.source = source }
}

/// Where a control in Control Center acts.
struct ControlSourceIntent: ControlConfigurationIntent {
  static let title: LocalizedStringResource = "Swirl"

  @Parameter(title: "Swirl")
  var source: TransferSourceEntity?

  init() {}
}

/// Where a control acts, and whether this device's rights there let it pause and resume, so that a server that only lets it look
/// gets a control that can't be pressed.
struct ControlRights: AppIntentControlValueProvider {
  struct Value: Sendable {
    var source: TransferSourceEntity?
    var mayControl = true
  }

  func previewValue(configuration: ControlSourceIntent) -> Value { Value(source: configuration.source) }

  func currentValue(configuration: ControlSourceIntent) async throws -> Value {
    let mayControl = if case .server(let server) = ServerRoute.place(of: configuration.source) { server.mayControl } else { true }
    return Value(source: configuration.source, mayControl: mayControl)
  }
}

extension SharedServers.Server {
  var rightsText: String {
    if mayManage { return String(localized: "Can manage everything") }
    if mayControl { return String(localized: "Can control transfers") }
    if mayAdd { return String(localized: "Can see and add transfers") }
    return String(localized: "Can see transfers")
  }
}

enum ServerOrderError: LocalizedError {
  /// The server that was chosen isn't paired any more.
  case gone
  /// This device's rights there don't allow it.
  case notAllowed(String)
  /// The app isn't running, and nothing else may connect with this device's key.
  case appClosed(String)
  /// It didn't answer in time. What was sent may still arrive, and the server then does it once.
  case noAnswer(String)

  var errorDescription: String? {
    switch self {
    case .gone: String(localized: "This server isn’t paired with this device any more.")
    case .notAllowed(let name): String(localized: "This device may not do that on “\(name)”.")
    case .appClosed(let name): String(localized: "Open Swirl to control “\(name)” from this device. Only the app holds this device’s key.")
    case .noAnswer(let name): String(localized: "“\(name)” didn’t answer in time. It may still do it.")
    }
  }
}

/// The app's side, in the app's own process: what does an order there, with its connection. Nil in the extensions.
@MainActor
enum ServerOrderDesk {
  static var performer: (@MainActor @Sendable (ServerOrder) async throws -> Void)?

  /// - Returns: False where no app is there to do it, such as in the widget extension.
  static func perform(_ order: ServerOrder) async throws -> Bool {
    guard let performer else { return false }
    try await performer(order)
    return true
  }
}

/// Where an intent's command goes.
enum ServerRoute {
  /// The least of the rights there that a command needs.
  enum Need: Sendable { case add, control, manage }

  /// Sends a command to the server that was chosen, or does nothing for this device, whose commands go their usual way.
  /// - Returns: The server it went to, or nil for this device.
  @discardableResult
  static func send(_ command: SharedCommand, for entity: TransferSourceEntity?, needs: Need) async throws -> SharedServers.Server? {
    let list = SharedServers.read()
    switch place(of: entity, in: list) {
    case .device: return nil
    case .gone: throw ServerOrderError.gone
    case .server(let server):
      let isAllowed =
        switch needs {
        case .add: server.mayAdd
        case .control: server.mayControl
        case .manage: server.mayManage
        }
      guard isAllowed else { throw ServerOrderError.notAllowed(server.name) }
      let order = ServerOrder(server: server.id, command: command)
      if try await ServerOrderDesk.perform(order) { return server }
      // In an extension: the app does it, if it runs. Otherwise nobody would, and the person is told why.
      guard list?.takesOrders() == true else { throw ServerOrderError.appClosed(server.name) }
      ServerOrders.send(order)
      return server
    }
  }

  /// What the person chose, or what Swirl shows.
  static func place(of entity: TransferSourceEntity?) -> SharedServers.Place { place(of: entity, in: SharedServers.read()) }

  private static func place(of entity: TransferSourceEntity?, in list: SharedServers?) -> SharedServers.Place {
    let source = entity?.source ?? .shown
    if let list { return list.place(of: source) }
    // Before the app has written anything, there's no server.
    if case .server = source { return .gone }
    return .device
  }
}

/// Which server a widget shows, for its views: the server's name, and only the buttons that its rights allow.
struct WidgetPlace: Hashable, Sendable {
  var server: SharedServers.Server?
  /// Whether the app does now what the buttons ask of the server. The Mac's widgets need it to run; an iPhone or iPad wakes it.
  var takesOrders = true

  var mayAdd: Bool { server?.mayAdd ?? true }
  var mayControl: Bool { server.map { $0.mayControl && takesOrders } ?? true }
  var mayManage: Bool { server.map { $0.mayManage && takesOrders } ?? true }
  /// Where its buttons act: the place that's shown in it, rather than whatever Swirl shows by the time one is pressed.
  var entity: TransferSourceEntity {
    server.map(TransferSourceEntity.init) ?? TransferSourceEntity(id: "device", name: String(localized: "This Device"))
  }

  /// One of the widget's links, with the place it shows, so that the app shows that one when it opens.
  func url(_ link: String) -> URL? {
    var components = URLComponents(string: link)
    components?.queryItems = [URLQueryItem(name: "server", value: server?.id ?? "")]
    return components?.url
  }
}

extension EnvironmentValues {
  @Entry var widgetPlace = WidgetPlace()
}

/// The server a widget shows, and how old that is, where it isn't current. Nothing for this device's own transfers.
struct PlaceLine: View {
  let state: SharedTransferState?
  @Environment(\.widgetPlace) private var place

  var body: some View {
    if let server = place.server {
      HStack(spacing: 3) {
        Image(systemName: "server.rack").imageScale(.small).accessibilityHidden(true)
        Text(verbatim: server.name).lineLimit(1)
        if let state, !state.appIsRunning {
          Text("As of \(Self.time(state.asOf ?? state.updated))").lineLimit(1).layoutPriority(1)
        }
      }
      .font(.caption2.weight(.medium))
      .foregroundStyle(.secondary)
      .accessibilityElement(children: .combine)
    }
  }

  /// The time alone for today, which is what it usually is, and the day too for anything older.
  static func time(_ date: Date) -> String {
    Calendar.current.isDateInToday(date) ? date.formatted(date: .omitted, time: .shortened) : date.formatted(.dateTime.day().month(.abbreviated).hour().minute())
  }
}

/// For a widget whose server was removed: there's nothing of it left to show.
struct GoneServerView: View {
  var body: some View {
    VStack(spacing: 8) {
      Image(systemName: "server.rack").font(.title2).foregroundStyle(.secondary).accessibilityHidden(true)
      Text("This server isn’t paired with this device any more. Edit the widget to choose another.")
        .font(.footnote).multilineTextAlignment(.center).foregroundStyle(.secondary)
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
  }
}

/// What a widget reads for its configuration.
struct WidgetSource {
  var state: SharedTransferState?
  var place = WidgetPlace()
  var isGone = false

  init(_ entity: TransferSourceEntity?) {
    switch ServerRoute.place(of: entity) {
    case .device: state = SharedTransferState.read()
    case .server(let server):
      place = WidgetPlace(server: server)
      #if os(macOS)
      // The extension can't reach a server, so its buttons are only there while the app does what they ask.
      place.takesOrders = SharedServers.read()?.takesOrders() == true
      #endif
      state = SharedTransferState.read(server: server.id)
    case .gone: isGone = true
    }
  }
}
