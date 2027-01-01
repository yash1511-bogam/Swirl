import AppKit
import TorrentEngine

/// How web downloads tell the person about themselves on a Mac: the way video and audio do, in the same notifications. The app
/// and the background part both run it (SwirlHost.swift).
extension SwirlHost {
  func connectWebDownloads() {
    web.onFailure = { [weak self] download, message in
      // Paired devices hear of it too (Engine+Hosted.swift), whatever this Mac's own notifications are set to.
      self?.tell(.webFailed(download, message: message))
      guard let self, self.settings.notifyOnErrors else { return }
      self.notifier.post(title: String(localized: "“\(download.name)” Stopped"), body: message, mediaID: download.id, sound: false)
    }
    web.onNotify = { [weak self] title, body, id in self?.notifier.post(title: title, body: body, mediaID: id, sound: false) }
    // A category's Shortcut runs without bringing it forward.
    web.onAutomation = { name, download in
      guard let url = CategoryStore.shortcutURL(named: name, input: download.fileURL?.path) else { return true }
      let configuration = NSWorkspace.OpenConfiguration()
      configuration.activates = false
      NSWorkspace.shared.open(url, configuration: configuration)
      return true
    }
    web.onRevealCloud = { [weak self] location in self?.onShow?(.cloud(location)) }
  }

  func notifyFinished(_ download: WebDownload) {
    guard settings.notifyOnCompletion else { return }
    notifier.post(title: String(localized: "Download Complete"), body: download.name, mediaID: download.id, sound: settings.playCompletionSound)
  }
}
