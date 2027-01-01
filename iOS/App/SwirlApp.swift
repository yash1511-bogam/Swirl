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
      .lockable(app.lock, isInFront: phase == .active)
      .modifier(KnowsTheDisplay())
      .shares(app)
      .onOpenURL { app.open($0) }
      #if DEBUG
      .modifier(DemoOptions())
      .defaultScrollAnchor(Demo.has("-end") ? .bottom : nil)
      #endif
    }
    .commands { SwirlCommands(app: app) }
    .onChange(of: phase) { old, new in
      switch new {
      case .active:
        app.lock.cameBack()
        app.becameActive()
        // Connections to paired servers end while Swirl is away, and come back with it.
        app.store.servers?.resume()
      case .inactive where old == .active:
        // Still in front, so that iOS starts its own downloads of what's lent at once, rather than when it suits it.
        app.lendWebDownloads()
      case .background:
        app.lock.wentAway()
        app.wentToBackground()
        app.store.servers?.suspend()
      default: break
      }
    }
  }
}

extension View {
  /// Everything the app's views share. UIKit lays out the sidebar's footer and the capsule above the tab bar by itself, and while
  /// the device is being turned, it does so before they inherit anything. So they get it directly.
  func shares(_ app: AppModel) -> some View {
    // While a paired server is shown, its feeds, downloads, cloud and uploads instead of this device's (ServerMirror.swift).
    let mirror = app.store.servers?.mirror
    return environment(app)
      .environment(app.store)
      .environment(app.settings)
      .environment(app.lock)
      .environment(app.phone)
      .environment(mirror?.feeds ?? app.feeds)
      .environment(mirror?.media ?? app.media)
      .environment(mirror?.web ?? app.web)
      .environment(mirror?.cloud ?? app.cloud)
      .environment(mirror?.uploads ?? app.uploads)
      .environment(mirror?.sync ?? app.sync)
      .environment(app.route)
      .environment(app.backups)
      .environment(app.navigator)
      .environment(app.conditions)
  }
}

final class AppDelegate: NSObject, UIApplicationDelegate {
  func application(_ application: UIApplication, didFinishLaunchingWithOptions options: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
    VideoTools.register()
    AppModel.shared.background.register()
    AppModel.shared.start()
    // Pushes from paired servers, in builds with the publisher's push service (RemotePush.swift).
    RemotePush.register()
    return true
  }

  /// iOS woke Swirl, or started it, because its background transfers have news about uploads.
  func application(_ application: UIApplication, handleEventsForBackgroundURLSession identifier: String, completionHandler: @escaping () -> Void) {
    let app = AppModel.shared
    // Or because its background downloads have parts of web downloads.
    if identifier == BackgroundDownloads.identifier { return app.systemDownloads.handleEvents(completionHandler) }
    app.systemUploads.handleEvents(for: identifier, isBusy: { app.uploads.isSending }, completionHandler)
  }

  func applicationWillTerminate(_ application: UIApplication) {
    let app = AppModel.shared
    app.widgets.appWillPause()
    app.serverWidgets.pause()
    // There are only a few seconds, but saving takes less than one.
    let session = app.store.session, isSaved = DispatchSemaphore(value: 0)
    Task.detached {
      await session.shutdown()
      isSaved.signal()
    }
    _ = isSaved.wait(timeout: .now() + 3)
  }
}
