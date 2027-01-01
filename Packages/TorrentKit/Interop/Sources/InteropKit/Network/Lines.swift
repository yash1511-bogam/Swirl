import Foundation

/// Bad lines, made with `tc` on the other client's only interface. netem shapes what leaves it; a policer on the way in
/// slows the other direction, so that a slow line is slow both ways.
public enum Lines {
  static let device = "eth0"

  static var clear: [[String]] {
    [["tc", "qdisc", "del", "dev", device, "root"], ["tc", "qdisc", "del", "dev", device, "ingress"]]
  }

  public static func commands(for line: Line) -> [[String]] {
    let root = ["tc", "qdisc", "replace", "dev", device, "root", "netem"]
    switch line {
    case .clean, .breaks:
      // A broken line starts clean; the runner breaks it while the data flows.
      return clear
    case .loss:
      return clear + [root + ["loss", "3%"]]
    case .delay:
      return clear + [root + ["delay", "120ms", "30ms", "distribution", "normal"]]
    case .reorder:
      return clear + [root + ["delay", "40ms", "reorder", "25%", "50%"]]
    case .slow:
      return clear + [
        root + ["rate", "2mbit"],
        ["tc", "qdisc", "replace", "dev", device, "handle", "ffff:", "ingress"],
        [
          "tc", "filter", "replace", "dev", device, "parent", "ffff:", "protocol", "all", "prio", "1", "u32", "match", "u32", "0", "0",
          "police", "rate", "2mbit", "burst", "64k", "drop",
        ],
      ]
    }
  }

  /// A clean line that's only as fast as `rate` ("16mbit"), both ways.
  public static func paced(_ rate: String) -> [[String]] {
    clear + [
      ["tc", "qdisc", "replace", "dev", device, "root", "netem", "rate", rate],
      ["tc", "qdisc", "replace", "dev", device, "handle", "ffff:", "ingress"],
      [
        "tc", "filter", "replace", "dev", device, "parent", "ffff:", "protocol", "all", "prio", "1", "u32", "match", "u32", "0", "0",
        "police", "rate", rate, "burst", "64k", "drop",
      ],
    ]
  }

  /// Nothing gets through: the cable is out.
  public static let cut: [[String]] = [["tc", "qdisc", "replace", "dev", device, "root", "netem", "loss", "100%"]]

  /// Resets every TCP connection with `address` ("10.66.0.30", "[fd66::30]") at once, from the client's side, which sends
  /// the other end a reset. It lists what it closed: nothing where the kernel can't close connections on request.
  public static func reset(_ address: String) -> [String] { ["ss", "--no-header", "--kill", "--tcp", "dst", address] }
}
