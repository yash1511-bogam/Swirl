import Foundation
import Glibc

/// What the kernel lets Swirl's guard for yt-dlp, FFmpeg and QuickJS use (Packages/TorrentKit/Linux/CLinux/ToolGuard.c), in the
/// guard's own plain words: it applies all of it once, starts no tool, and says what took. The three are one program, so its answer
/// holds for each. The server logs this when it starts, and `swirl-server check` prints it, so that whoever runs the server knows
/// what this system leaves out.
enum ToolIsolation {
  static func report(tools: String?) -> String {
    let program = (tools ?? Defaults.tools) + "/ffmpeg"
    guard access(program, X_OK) == 0 else { return "nothing: Swirl's guard isn't among the tools, so video and audio can't work" }
    guard access((tools ?? Defaults.tools) + "/ytdlp", X_OK) == 0 else { return "nothing: Swirl's guard for yt-dlp isn't among the tools, so video and audio can't work" }
    guard let output = try? Posix.pipe() else { return "unknown: Swirl's guard can't be asked" }
    let null = Glibc.open("/dev/null", O_RDWR | O_CLOEXEC)
    defer { if null >= 0 { close(null) } }
    let pid: pid_t
    do {
      pid = try Posix.spawn(
        program, ["--swirl-isolation"], environment: ["PATH=/usr/bin:/bin", "LANG=C.UTF-8"], descriptors: [(0, null), (1, output.write), (2, null)])
    } catch {
      close(output.read)
      close(output.write)
      return "nothing: Swirl's guard doesn't start"
    }
    close(output.write)
    defer { close(output.read) }
    var text = Data()
    let deadline = DispatchTime.now().uptimeNanoseconds + 5_000_000_000
    while text.count < 1024 {
      let now = DispatchTime.now().uptimeNanoseconds
      guard now < deadline else { break }
      var watched = pollfd(fd: output.read, events: Int16(POLLIN), revents: 0)
      let ready = poll(&watched, 1, Int32((deadline - now) / 1_000_000) + 1)
      if ready < 0, errno == EINTR { continue }
      guard ready > 0, let chunk = Posix.read(output.read, limit: 1024) else { break }
      text.append(chunk)
    }
    // Collected here: this runs before the server's reaper does. One that hangs is ended.
    var status: Int32 = 0
    if waitpid(pid, &status, WNOHANG) == 0 {
      kill(pid, SIGKILL)
      _ = waitpid(pid, &status, 0)
    }
    // Only the guard's own words, which name nothing of anyone's.
    let words = String(decoding: text, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    guard !words.isEmpty, words.count <= 400, words.allSatisfy({ $0.isASCII && !$0.isNewline }) else { return "unknown: Swirl's guard didn't say" }
    return words
  }
}
