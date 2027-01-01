import CloudStorage
import NetworkRoute
import SwiftUI

/// Says under the uploads whether they go on once the person leaves Swirl. iOS sends them itself where it can: to cloud
/// services, while cloud traffic goes direct. Servers that need Swirl's own connections only get them while Swirl runs.
struct BackgroundUploadNote: View {
  @Environment(CloudStore.self) private var cloud
  @Environment(CloudUploads.self) private var uploads
  let account: UUID

  var body: some View {
    // While the conditions hold back every transfer, that comes first: nothing goes, whichever way it could.
    if uploads.isHeld {
      note("Uploads wait until the conditions you chose for transfers allow them.", symbol: "pause.circle")
    } else {
      note(text, symbol: symbol)
    }
  }

  private func note(_ text: LocalizedStringKey, symbol: String) -> some View {
    Label(text, systemImage: symbol)
      .font(.footnote)
      .foregroundStyle(.secondary)
      .fixedSize(horizontal: false, vertical: true)
      .frame(maxWidth: .infinity, alignment: .leading)
      .accessibilityElement(children: .combine)
  }

  private var canGoOn: Bool { cloud.drive(account)?.canHandOverUploads == true }

  private var text: LocalizedStringKey {
    if !canGoOn {
      return "iOS can’t send uploads to this kind of server by itself, so they go on only while Swirl is open, and for a short while after you leave it."
    }
    if NetworkRouter.shared.decide(for: .cloud) != .direct {
      return "Your privacy settings send cloud traffic through a proxy or a single network, which iOS can’t use by itself. Uploads go on while Swirl is open."
    }
    return "iOS goes on sending these uploads after you leave Swirl, also while the device is locked. Closing Swirl in the app switcher stops them until you open it again."
  }

  private var symbol: String { canGoOn ? "arrow.up.circle" : "exclamationmark.circle" }
}
