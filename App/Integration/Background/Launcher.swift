import SwiftUI

/// Where Swirl's program starts: as the app, or as its background part when launchd starts it for "Keep working in the
/// background" (BackgroundAgent.swift). The app takes the library first, from the background part if that has it, so that
/// nothing reads it while something else writes it.
@main
enum SwirlLauncher {
  @MainActor static func main() {
    if BackgroundAgent.isRequested { BackgroundAgent.run() }
    AppLibrary.take()
    SwirlApp.main()
  }
}
