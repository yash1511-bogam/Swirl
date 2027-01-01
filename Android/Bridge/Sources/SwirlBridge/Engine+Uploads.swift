import CloudStorage
import Foundation

/// Files from this device that arrived in the cloud: how sure it is that each arrived whole, and reading one back.
extension Engine {
  /// For the `uploads` event.
  var finishedUploads: [JSON.Object] {
    uploads.done.map { item in
      JSON.object([
        "id": item.id.uuidString, "name": item.name, "location": JSON.encode(item.location), "size": item.size,
        "verification": item.verification.rawValue, "canCompare": item.canCompare, "isComparing": uploads.comparing.contains(item.id),
        "problem": uploads.comparisonProblems[item.id],
      ])
    }
  }

  /// `uploads.compare` {id}: reads a file that arrived back, and compares it with what was sent. `uploads.clear` {id}: forgets
  /// the files that arrived in a connection, which stay where they are.
  func uploadsCall(_ method: String, _ a: Arguments) async throws -> Any? {
    switch method {
    case "uploads.compare": uploads.compare(try a.uuid())
    case "uploads.clear": uploads.clearFinished(in: try a.uuid())
    default: throw BridgeError.unknownMethod(method)
    }
    return nil
  }
}
