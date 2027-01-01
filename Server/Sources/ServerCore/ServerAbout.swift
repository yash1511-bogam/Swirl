import Foundation

/// What Swirl Server says about itself in a diagnostics report, which a paired device can ask for: its version, the system
/// and the kind of computer, never its name or anything else that tells whose or where it is.
public enum ServerAbout {
  /// The `app`, `system` and `device` of the bridge's `diagnostics.report`.
  public static func arguments(version: String, kernel: String?, architecture: String, memory: UInt64, cores: Int) -> [String: String] {
    let release = kernel.map(clean).flatMap { $0.isEmpty ? nil : $0 }
    return [
      "app": "Swirl Server \(clean(version))",
      "system": release.map { "Linux \($0)" } ?? "Linux",
      "device": "server, \(clean(architecture)), \(memory / 1_073_741_824) GB memory, \(max(cores, 1)) cores",
    ]
  }

  /// The call's arguments with these where they're missing, as they are from afar: remote control leaves out what a device says
  /// about itself (RemoteKit's FromAfar.swift).
  public static func filling(_ arguments: Data, with about: [String: String]) -> Data {
    guard var object = (try? JSONSerialization.jsonObject(with: arguments)) as? [String: Any] else { return arguments }
    for (key, value) in about where (object[key] as? String)?.isEmpty ?? true { object[key] = value }
    return (try? JSONSerialization.data(withJSONObject: object)) ?? arguments
  }

  /// Letters, digits and a few signs, at most 64 of them: what the kernel calls itself can be anything.
  static func clean(_ text: String) -> String {
    let kept = text.unicodeScalars.filter { $0.isASCII && (CharacterSet.alphanumerics.contains($0) || ".-+_~".unicodeScalars.contains($0)) }
    return String(String.UnicodeScalarView(kept.prefix(64)))
  }
}
