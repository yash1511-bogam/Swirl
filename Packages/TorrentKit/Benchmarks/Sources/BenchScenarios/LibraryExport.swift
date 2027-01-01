import BenchKit
import Foundation

/// A library of paused transfers for the phones, made by the engine itself, so that their apps can be measured opening and
/// scrolling as many transfers as the Mac does.
public enum LibraryExport {
  /// Writes `Library.sqlite` into `output`. `downloads` is where the transfers would be saved, which on a phone has to be
  /// inside the app's own folder.
  public static func make(count: Int, output: URL, downloads: URL) async throws {
    try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
    let database = output.appending(path: "Library.sqlite")
    for suffix in ["", "-wal", "-shm"] { Workspace.remove(URL(filePath: database.path + suffix)) }
    var plan = SubjectPlan(role: .prepare, database: database.path, downloads: downloads.path, timeout: 3_600)
    plan.library = .transfers(count: count)
    try await LibraryMaker.make(
      .transfers(count: count), plan: plan, configuration: EngineSettings().configuration(downloads: downloads), workspace: Workspace.standard())
  }
}
