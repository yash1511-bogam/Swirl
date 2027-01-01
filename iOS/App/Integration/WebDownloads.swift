import SwiftUI
import TorrentEngine

/// How web downloads tell the person about themselves on iPhone and iPad: the way video and audio do, in the same
/// notifications, which open where both are.
extension AppModel {
  func connectWebDownloads() {
    web.onFailure = { [weak self] download, message in
      guard let self, self.settings.notifyOnErrors else { return }
      self.notifier.failed(download.name, reason: message, subject: .media(download.id))
    }
    web.onNotify = { [weak self] title, body, id in self?.notifier.afterwards(title, body: body, subject: .media(id)) }
    // iOS opens Shortcuts only for an app that's in front. Otherwise it waits until Swirl is open again.
    web.onAutomation = { name, download in
      guard let url = CategoryStore.shortcutURL(named: name, input: download.fileURL?.path) else { return true }
      guard UIApplication.shared.applicationState == .active else { return false }
      UIApplication.shared.open(url)
      return true
    }
    web.onRevealCloud = { [weak self] in self?.store.show($0) }
  }

  /// What a notification about a web download offers: its file, trying again, or sharing it.
  func performOnWebDownload(_ action: Notifier.Action, _ id: String) {
    guard let download = web.download(id) else { return }
    switch action {
    case .files, .play: web.reveal(id: id)
    case .retry: web.retry(id)
    case .share: if let url = download.fileURL { ShareSheet.present([url]) }
    case .open: break
    }
  }
}
