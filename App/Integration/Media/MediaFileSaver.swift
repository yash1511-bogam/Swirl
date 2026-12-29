import Darwin
import Foundation

/// Saves a file that the media service has finished. The app does this itself because only it has
/// access to the folder the person chose.
enum MediaFileSaver {
  @concurrent
  static func save(_ file: FileHandle, named name: String, in folder: URL) async throws -> URL {
    defer { try? file.close() }
    let destination = available(name, in: folder)
    // On the same disk this takes no time or space, however large the file is.
    if fclonefileat(file.fileDescriptor, AT_FDCWD, destination.path, 0) == 0 { return destination }
    // To another disk it's copied, which takes a while. Until it's complete, its name says so.
    let part = available(destination.lastPathComponent + ".part", in: folder)
    let output = open(part.path, O_WRONLY | O_CREAT | O_EXCL, 0o644)
    guard output >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    defer { close(output) }
    func fail() -> POSIXError {
      let code = POSIXErrorCode(rawValue: errno) ?? .EIO
      unlink(part.path)
      return POSIXError(code)
    }
    guard fcopyfile(file.fileDescriptor, output, nil, copyfile_flags_t(COPYFILE_DATA)) == 0 else { throw fail() }
    let final = available(name, in: folder)
    guard rename(part.path, final.path) == 0 else { throw fail() }
    return final
  }

  /// Never replaces a file: like Finder, a second "Clip.mp4" becomes "Clip 2.mp4".
  static func available(_ name: String, in folder: URL) -> URL {
    let safe = (name as NSString).lastPathComponent
    let first = folder.appending(path: safe, directoryHint: .notDirectory)
    guard FileManager.default.fileExists(atPath: first.path) else { return first }
    let base = first.deletingPathExtension().lastPathComponent
    let ext = first.pathExtension
    var number = 2
    while true {
      let url = folder.appending(path: ext.isEmpty ? "\(base) \(number)" : "\(base) \(number).\(ext)", directoryHint: .notDirectory)
      if !FileManager.default.fileExists(atPath: url.path) { return url }
      number += 1
    }
  }
}
