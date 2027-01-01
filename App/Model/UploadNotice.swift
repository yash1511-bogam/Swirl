import Foundation

/// What the notification says once everything on its way to the cloud arrived, in the same words on every device.
enum UploadNotice {
  static func title(count: Int) -> String {
    count == 1 ? String(localized: "Upload Complete") : String(localized: "Uploads Complete")
  }

  static func body(count: Int, name: String) -> String {
    count == 1 ? name : String(localized: "Files: \(count)")
  }
}
