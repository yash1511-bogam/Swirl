import SwiftUI
import UIKit

@main
struct SwirlApp: App {
  @UIApplicationDelegateAdaptor(AppDelegate.self) private var delegate
  @Environment(\.scenePhase) private var phase
  @AppStorage("hasCompletedOnboarding") private var isSetUp = false
  @State private var film = LogoFilm()
  private let app = AppModel.shared

  var body: some Scene {
    WindowGroup {
      ZStack {
        RootView()
        if !isSetUp { WelcomeView { isSetUp = true }.transition(.opacity).zIndex(1) }
        if film.isPlaying { LogoFilmView().zIndex(2).transition(.identity) }
      }
      .environment(film)
      .modifier(KnowsTheDisplay())
      .shares(app)
      .onOpenURL { app.open($0) }
      #if DEBUG
      .modifier(DemoOptions())
      .defaultScrollAnchor(Demo.has("-end") ? .bottom : nil)
      #endif
    }
    .commands { SwirlCommands(app: app) }
    .onChange(of: phase) { _, new in
      switch new {
      case .active: app.becameActive()
      case .background: app.wentToBackground()
      default: break
      }
    }
  }
}

extension View {
  /// Everything the app's views share. UIKit lays out the sidebar's footer and the capsule above the tab bar by itself, and while
  /// the device is being turned, it does so before they inherit anything. So they get it directly.
  func shares(_ app: AppModel) -> some View {
    environment(app)
      .environment(app.store)
      .environment(app.settings)
      .environment(app.phone)
      .environment(app.feeds)
      .environment(app.media)
      .environment(app.cloud)
      .environment(app.uploads)
      .environment(app.navigator)
      .environment(app.conditions)
  }
}

final class AppDelegate: NSObject, UIApplicationDelegate {
  func application(_ application: UIApplication, didFinishLaunchingWithOptions options: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
    VideoTools.register()
    AppModel.shared.background.register()
    AppModel.shared.start()
    return true
  }

  func applicationWillTerminate(_ application: UIApplication) {
    let app = AppModel.shared
    app.widgets.appWillPause()
    // There are only a few seconds, but saving takes less than one.
    let session = app.store.session, isSaved = DispatchSemaphore(value: 0)
    Task.detached {
      await session.shutdown()
      isSaved.signal()
    }
    _ = isSaved.wait(timeout: .now() + 3)
  }
}
