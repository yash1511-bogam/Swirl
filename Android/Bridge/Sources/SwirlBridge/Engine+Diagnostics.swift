import Foundation
import TorrentEngine

extension Engine {
  /// `diagnostics.report` {app, system, device} → {text}: the diagnostics report that the person makes and shares themselves
  ///, with what Kotlin knows about the app and the phone. Kotlin shows all of it, and only the person shares it. Without
  /// them, such as from afar, where remote control leaves out what a device says (RemoteKit's FromAfar.swift), the host describes
  /// itself: the Mac its own, Swirl Server what its engine was told (EngineChild).
  func diagnosticsCall(_ method: String, _ a: Arguments) async throws -> Any? {
    switch method {
    case "diagnostics.report":
      let own = AppDiagnostics.about()
      let about = AppDiagnostics.About(app: a.optionalText("app") ?? own.app, system: a.optionalText("system") ?? own.system, device: a.optionalText("device") ?? own.device)
      return ["text": await AppDiagnostics.report(store: store, about: about)]
    default: throw BridgeError.unknownMethod(method)
    }
  }
}
