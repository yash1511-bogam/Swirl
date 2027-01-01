import SwiftUI

/// What becomes of files from the web while Swirl isn't open. iOS loads them by itself, but it can't go through Swirl's
/// proxy or VPN, so while web downloads do, they wait for Swirl.
struct WebDownloadsInBackground: View {
  @Environment(AppModel.self) private var app

  var body: some View {
    Section {
      if app.web.systemNotice != nil {
        Label {
          Text("Web downloads go through Swirl’s proxy or VPN, so iOS can’t download them while Swirl isn’t open.")
        } icon: {
          Image(systemName: "exclamationmark.circle").foregroundStyle(.orange).accessibilityHidden(true)
        }
        .font(.subheadline)
      }
    } header: {
      Text("Files from the Web")
    } footer: {
      Text("While Swirl isn’t open, iOS downloads files from the web by itself, also after it ended Swirl, and Swirl takes them in when it opens. Closing Swirl in the app switcher stops that until you open it again.")
    }
  }
}
