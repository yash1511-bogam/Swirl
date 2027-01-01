/// One line of the server's log. Under systemd, standard error goes to the journal, which reads the level from `<N>` in front
/// (sd-daemon(3)); elsewhere, such as in a container, the level is written out. A message never starts a line of its own.
public enum LogLine {
  /// - Parameters:
  ///   - priority: syslog's, from 0 (emergency) to 7 (debug).
  ///   - user: The person's place in the settings file, for their engine's messages.
  public static func format(priority: Int, level: String, tag: String, text: String, user: Int?, forJournal: Bool) -> String {
    let flat = text.replacing("\n", with: " ").replacing("\r", with: " ")
    let who = user.map { " user \($0)" } ?? ""
    if forJournal { return "<\(min(max(priority, 0), 7))>\(tag)\(who): \(flat)\n" }
    return "\(level) \(tag)\(who): \(flat)\n"
  }
}
