import Foundation

extension UnfinishedUpload {
  /// One that another Swirl keeps, as its `unfinished` state describes it (Docs/MOBILE.md): to show, never to remove here. It
  /// has nothing a service needs to remove it, which stays on that Swirl; asking it to remove one goes there by its `id`.
  public init(
    shown id: String, kind: Kind, path: String, shownPath: String, started: Date?, stored: Int64?, isAtLeast: Bool, expires: Date?, isSwirls: Bool
  ) {
    self.id = id
    self.kind = kind
    self.path = path
    self.shownPath = shownPath
    self.started = started
    self.stored = stored
    self.isAtLeast = isAtLeast
    self.expires = expires
    self.isSwirls = isSwirls
    token = ""
  }
}
