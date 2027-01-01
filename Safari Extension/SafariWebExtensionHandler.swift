import Foundation
import SafariServices
#if os(macOS)
import AppKit
#else
import UserNotifications
#endif

/// Takes what Safari's "Download with Swirl" hands over: the address of a link, picture, film or page, and the page it's
/// on. It goes to the app through the shared folder, the way what's shared does (`SharedInbox`). Never cookies or anything
/// else of the page: the extension doesn't read them, and Swirl asks for a sign-in where a site needs one.
///
/// The Mac opens Swirl with it right away. iOS doesn't let an extension open its app, so a notification offers to, and Swirl
/// takes it the next time it's in front.
final class SafariWebExtensionHandler: NSObject, NSExtensionRequestHandling {
  func beginRequest(with context: NSExtensionContext) {
    let message = (context.inputItems.first as? NSExtensionItem)?.userInfo?[SFExtensionMessageKey] as? [String: Any]
    var added = false
    if let link = Self.address(message?["url"]) {
      let page = Self.address(message?["page"]).flatMap { $0.lowercased().hasPrefix("http") ? $0 : nil }
      do {
        try SharedInbox.add(.download(link, page: page))
        added = true
        Self.offerToOpen(link)
      } catch {
        added = false
      }
    }
    let response = NSExtensionItem()
    response.userInfo = [SFExtensionMessageKey: ["added": added]]
    context.completeRequest(returningItems: [response], completionHandler: nil)
  }

  /// An address from a page, which anyone may have written: one line, not too long, of a kind Swirl takes.
  static func address(_ value: Any?) -> String? {
    guard let text = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty, text.utf8.count <= 8_192,
      !text.contains(where: { $0.isNewline || $0 == "\0" }), let url = URL(string: text), let scheme = url.scheme?.lowercased(),
      ["http", "https", "ftp", "ftps", "sftp", "magnet"].contains(scheme)
    else { return nil }
    return text
  }

  private static func offerToOpen(_ link: String) {
    #if os(macOS)
    guard let app = URL(string: "swirl://shared") else { return }
    DispatchQueue.main.async { NSWorkspace.shared.open(app) }
    #else
    // A tap on the notification opens Swirl, which takes the download then. Without permission for notifications, it waits.
    let content = UNMutableNotificationContent()
    content.title = String(localized: "Added to Swirl")
    content.body = String(localized: "\(URL(string: link)?.host() ?? link): it starts as soon as you open Swirl.")
    content.threadIdentifier = "shared"
    let done = DispatchSemaphore(value: 0)
    UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "shared", content: content, trigger: nil)) { _ in done.signal() }
    _ = done.wait(timeout: .now() + 2)
    #endif
  }
}
