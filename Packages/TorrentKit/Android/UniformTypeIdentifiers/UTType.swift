/// The media types players ask for, by file extension.
public struct UTType: Sendable {
  public let preferredMIMEType: String?

  public init?(filenameExtension: String) {
    guard let type = Self.types[filenameExtension.lowercased()] else { return nil }
    preferredMIMEType = type
  }

  private static let types = [
    "mp4": "video/mp4", "m4v": "video/mp4", "mov": "video/quicktime", "mkv": "video/x-matroska", "webm": "video/webm",
    "avi": "video/x-msvideo", "flv": "video/x-flv", "wmv": "video/x-ms-wmv", "mpg": "video/mpeg", "mpeg": "video/mpeg",
    "ts": "video/mp2t", "m2ts": "video/mp2t", "3gp": "video/3gpp", "ogv": "video/ogg",
    "mp3": "audio/mpeg", "m4a": "audio/mp4", "aac": "audio/aac", "flac": "audio/flac", "wav": "audio/wav", "ogg": "audio/ogg",
    "oga": "audio/ogg", "opus": "audio/ogg", "aiff": "audio/aiff", "wma": "audio/x-ms-wma",
    "jpg": "image/jpeg", "jpeg": "image/jpeg", "png": "image/png", "gif": "image/gif", "webp": "image/webp", "heic": "image/heic",
    "pdf": "application/pdf", "epub": "application/epub+zip", "zip": "application/zip", "txt": "text/plain", "nfo": "text/plain",
    "srt": "application/x-subrip", "vtt": "text/vtt", "html": "text/html", "json": "application/json",
  ]
}
