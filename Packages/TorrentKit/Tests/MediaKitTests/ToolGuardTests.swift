#if os(Linux)
import CLinux
import Foundation
import Testing

/// Swirl Server's guard for FFmpeg (Packages/TorrentKit/Linux/CLinux/ToolGuard.c) decides from the command line what a run may
/// reach, the way FFmpeg itself reads it, before the kernel's limits apply. yt-dlp makes that command line from what sites say,
/// so most of these are what a hostile site or file could make of it.
@Suite("FFmpeg's guard on Linux")
struct ToolGuardTests {
  enum Outcome: Equatable {
    case runs([String], network: Int)
    case refused(String)

    var isRefused: Bool {
      if case .refused = self { return true }
      return false
    }
  }

  static let relay = "http://mediaTools:secret@127.0.0.1:41000"
  static let web = ["-protocol_whitelist", "http,https,tls,tcp,httpproxy,crypto,data", "-http_proxy", relay]
  static let formats =
    "matroska,webm,mov,mp4,m4a,3gp,3g2,mj2,avi,asf,asf_o,flv,live_flv,mpegts,mpeg,mpegvideo,m4v,h264,hevc,av1,obu,ivf,vc1,ogg,mp3,aac,ac3,eac3,"
    + "dts,dtshd,truehd,flac,wav,w64,aiff,caf,au,amr,ape,tta,wv,tak,mpc,mpc8,rm,dv,mjpeg,mxf,nut,gif,xwma"

  /// What the guard makes of FFmpeg's arguments with these variables: http_proxy, SWIRL_ADDRESS and SWIRL_FOLDER.
  static func guarded(_ arguments: [String], proxy: String? = nil, address: String? = nil, folder: String? = nil) -> Outcome {
    let all = ["ffmpeg"] + arguments
    let copies = all.map { strdup($0)! }
    let variables = [proxy, address, folder].map { $0.map { strdup($0)! } }
    // The policy points into these until the arguments are made.
    let why = UnsafeMutablePointer<CChar>.allocate(capacity: 512)
    let full = UnsafeMutablePointer<CChar>.allocate(capacity: 4096)
    defer {
      for copy in copies { free(copy) }
      for variable in variables { free(variable) }
      why.deallocate()
      full.deallocate()
    }
    var policy = swirl_guard_policy()
    guard swirl_guard_policy_from(variables[0], variables[1], variables[2], &policy, full, 4096, why, 512) == 0 else {
      return .refused(String(cString: why))
    }
    let pointers = copies.map { UnsafePointer($0) }
    var result = [UnsafePointer<CChar>?](repeating: nil, count: all.count * 7 + 8)
    var network: Int32 = -1
    let count = swirl_guard_ffmpeg_arguments(Int32(all.count), pointers, &policy, &result, Int32(result.count), &network, why, 512)
    guard count >= 0 else { return .refused(String(cString: why)) }
    return .runs(result[..<Int(count)].map { String(cString: $0!) }, network: Int(network))
  }

  /// A download's folder, with the parts yt-dlp fetched, as a full path without links.
  static func folder() throws -> String {
    let url = FileManager.default.temporaryDirectory.appending(path: "guard-\(UUID().uuidString)", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    for name in ["Film.f137.mp4", "Film.f140.m4a", "Film.meta"] { _ = FileManager.default.createFile(atPath: url.appending(path: name).path, contents: Data([0])) }
    return try #require(realpath(url.path, nil).map { pointer in
      defer { free(pointer) }
      return String(cString: pointer)
    })
  }

  @Test func whatSwirlAndYtdlpRunIsAllowed() throws {
    let folder = try Self.folder()
    defer { try? FileManager.default.removeItem(atPath: folder) }
    // yt-dlp puts picture and sound together in the download's folder: no network at all.
    let merge = [
      "-y", "-loglevel", "repeat+info", "-i", "file:\(folder)/Film.f137.mp4", "-i", "file:\(folder)/Film.f140.m4a", "-c", "copy", "-map", "0:v:0",
      "-map", "1:a:0", "-movflags", "+faststart", "file:\(folder)/Film.temp.mp4",
    ]
    #expect(
      Self.guarded(merge, proxy: Self.relay, address: "localhost:41000", folder: folder)
        == .runs(
          [
            "ffmpeg", "-y", "-loglevel", "repeat+info", "-protocol_whitelist", "file,data", "-i", "file:\(folder)/Film.f137.mp4", "-protocol_whitelist",
            "file,data", "-i", "file:\(folder)/Film.f140.m4a", "-c", "copy", "-map", "0:v:0", "-map", "1:a:0", "-movflags", "+faststart",
            "file:\(folder)/Film.temp.mp4",
          ], network: SWIRL_GUARD_NO_NETWORK))
    // FFmpeg fetches a stream in many parts for yt-dlp, through the relay, into a pipe. A header that looks like an address
    // is only a value.
    let stream = ["-y", "-hide_banner", "-headers", "Referer: https://site.example/\r\n", "-i", "https://cdn.example/master.m3u8", "-c", "copy", "-f", "mpegts", "-"]
    #expect(
      Self.guarded(stream, proxy: Self.relay)
        == .runs(
          ["ffmpeg", "-y", "-hide_banner", "-headers", "Referer: https://site.example/\r\n"] + Self.web
            + ["-i", "https://cdn.example/master.m3u8", "-c", "copy", "-f", "mpegts", "-"], network: SWIRL_GUARD_RELAY))
    // Swirl joins what comes through pipes: no variables, no files, no network.
    let join = ["-hide_banner", "-loglevel", "error", "-nostdin", "-y", "-i", "pipe:3", "-i", "pipe:4", "-map", "0:v:0", "-map", "1:a:0", "-f", "matroska", "pipe:1"]
    #expect(
      Self.guarded(join)
        == .runs(
          [
            "ffmpeg", "-hide_banner", "-loglevel", "error", "-nostdin", "-y", "-protocol_whitelist", "pipe,fd", "-i", "pipe:3", "-protocol_whitelist", "pipe,fd",
            "-i", "pipe:4", "-map", "0:v:0", "-map", "1:a:0", "-f", "matroska", "pipe:1",
          ], network: SWIRL_GUARD_NO_NETWORK))
    // yt-dlp asks for the version and what FFmpeg has.
    #expect(Self.guarded(["-bsfs"], proxy: Self.relay) == .runs(["ffmpeg", "-bsfs"], network: SWIRL_GUARD_NO_NETWORK))
    #expect(Self.guarded(["-version"]) == .runs(["ffmpeg", "-version"], network: SWIRL_GUARD_NO_NETWORK))
    // The server converts what its engine serves on this device, and reads nothing else.
    let play = ["-nostdin", "-ss", "12.000", "-i", "http://127.0.0.1:8000/key/Film.mkv", "-vf", "scale=-2:min(720\\,ih)", "-f", "mp4", "pipe:1"]
    #expect(
      Self.guarded(play, address: "localhost:8000")
        == .runs(
          [
            "ffmpeg", "-nostdin", "-ss", "12.000", "-protocol_whitelist", "http,tcp", "-format_whitelist", Self.formats, "-i", "http://127.0.0.1:8000/key/Film.mkv",
            "-vf", "scale=-2:min(720\\,ih)", "-f", "mp4", "pipe:1",
          ], network: SWIRL_GUARD_LOCAL))
    #expect(!Self.guarded(["-i", "http://localhost:8000/x.mkv", "pipe:1"], address: "localhost:8000").isRefused)
  }

  @Test func onlyHttpAndHttpsGoOutAndOnlyThroughTheRelay() throws {
    let folder = try Self.folder()
    defer { try? FileManager.default.removeItem(atPath: folder) }
    let refused = [
      "rtmp://live.example/app/stream", "rtmps://live.example/app", "rtsp://camera.example/1", "tcp://198.51.100.7:80", "udp://198.51.100.7:1234",
      "tls://example.com:443", "srt://198.51.100.7:9000", "ftp://example.com/v.mp4", "rtp://198.51.100.7:5004", "sftp://example.com/v", "smb://nas/v",
      "gopher://example.com/", "unix:/run/dbus/system_bus_socket", "concat:https://a.example/1.ts|https://b.example/2.ts", "subfile,,start,0,end,0,,:https://a.example/v",
      "crypto+https://a.example/v.ts", "hls+https://a.example/v.m3u8", "async:https://a.example/v", "cache:https://a.example/v", "HTTP://example.com/v.mp4",
      "icecast://example.com/s", "mmsh://example.com/s", "rtmpt://example.com/s", "zmq:tcp://198.51.100.7:5555", "ipfs://bafy/v", ":https://a.example/v",
    ]
    for input in refused {
      #expect(Self.guarded(["-i", input, "file:\(folder)/out.mp4"], proxy: Self.relay, folder: folder).isRefused, "\(input)")
    }
    #expect(
      Self.guarded(["-i", "rtmp://live.example/app", "pipe:1"], proxy: Self.relay) == .refused("Swirl's relay can't carry rtmp: only http and https go out."))
    // The web without the relay, and this device from a run that reads from the web.
    #expect(Self.guarded(["-i", "https://example.com/v.mp4", "pipe:1"]) == .refused("Video and audio only go out through Swirl's relay."))
    #expect(Self.guarded(["-i", "https://example.com/v.mp4", "pipe:1"], address: "localhost:8000") == .refused("Video and audio only go out through Swirl's relay."))
    for local in ["http://127.0.0.1:8471/metrics", "http://localhost:41000/", "http://[::1]:7443/", "https://127.0.0.1/", "http://evil.example@127.0.0.1:9/"] {
      #expect(
        Self.guarded(["-i", local, "pipe:1"], proxy: Self.relay) == .refused("Video and audio from the web don't read from this device."), "\(local)")
    }
    // Only the one port that was asked for, and only plain http.
    #expect(Self.guarded(["-i", "http://127.0.0.1:8001/x.mkv", "pipe:1"], address: "localhost:8000").isRefused)
    #expect(Self.guarded(["-i", "https://127.0.0.1:8000/x.mkv", "pipe:1"], address: "localhost:8000").isRefused)
    // A name under localhost is someone else's, looked up past the relay if it went straight: it goes through the relay.
    #expect(Self.guarded(["-i", "http://evil.localhost/x.m3u8", "pipe:1"], proxy: Self.relay) == .runs(["ffmpeg"] + Self.web + ["-i", "http://evil.localhost/x.m3u8", "pipe:1"], network: SWIRL_GUARD_RELAY))
    // Files outside the download, and links out of it.
    let outside = FileManager.default.temporaryDirectory.appending(path: "outside-\(UUID().uuidString)").path
    _ = FileManager.default.createFile(atPath: outside, contents: Data([0]))
    defer { try? FileManager.default.removeItem(atPath: outside) }
    try FileManager.default.createSymbolicLink(atPath: folder + "/link.mp4", withDestinationPath: outside)
    for input in ["/etc/passwd", "file:/etc/passwd", "file:\(folder)/../\(URL(filePath: outside).lastPathComponent)", "\(folder)/link.mp4", "\(folder)/missing.mp4"] {
      #expect(Self.guarded(["-i", input, "file:\(folder)/out.mp4"], proxy: Self.relay, folder: folder).isRefused, "\(input)")
    }
    #expect(Self.guarded(["-i", "file:\(folder)/Film.f137.mp4", "pipe:1"]).isRefused)
  }

  @Test func whatItWritesStaysInItsFolder() throws {
    let folder = try Self.folder()
    defer { try? FileManager.default.removeItem(atPath: folder) }
    try FileManager.default.createSymbolicLink(atPath: folder + "/link.mp4", withDestinationPath: "/tmp/elsewhere.mp4")
    let outputs = [
      "udp://198.51.100.7:1234", "tcp://198.51.100.7:80", "rtmp://live.example/app", "http://example.com/upload", "https://example.com/upload", "srt://198.51.100.7:1",
      "icecast://source:pw@example.com/s", "/var/lib/swirl/Library.sqlite", "file:/etc/cron.d/x", "\(folder)/../escape.mp4", "file:\(folder)/link.mp4", "\(folder)/",
    ]
    for output in outputs {
      #expect(Self.guarded(["-i", "pipe:3", "-f", "mpegts", output], proxy: Self.relay, folder: folder).isRefused, "\(output)")
    }
    // Without a folder, only pipes.
    #expect(Self.guarded(["-i", "pipe:3", "file:/tmp/x.mkv"]) == .refused("It may only write to the pipes it's handed here."))
    #expect(!Self.guarded(["-i", "pipe:3", "-f", "null", "/dev/null"]).isRefused)
    #expect(!Self.guarded(["-i", "pipe:3", "-f", "matroska", "file:\(folder)/Film.mkv"], folder: folder).isRefused)
    // Formats that write elsewhere than the one name.
    for format in ["tee", "segment", "hls", "dash", "fifo", "rtp", "rtsp", "whip", "sdl2", "alsa"] {
      #expect(Self.guarded(["-i", "pipe:3", "-f", format, "file:\(folder)/out"], folder: folder).isRefused, "\(format)")
    }
    // What comes after a flag, or after "--", is an output, however it looks.
    for flag in ["-y", "-shortest", "-nostats", "-noautorotate", "-vn", "-copyts", "-hide_banner"] {
      #expect(Self.guarded(["-i", "pipe:3", flag, "udp://198.51.100.7:1"]).isRefused, "\(flag)")
    }
    #expect(Self.guarded(["-i", "pipe:3", "--", "udp://198.51.100.7:1"]).isRefused)
    // While the value of an option is only a value.
    #expect(!Self.guarded(["-i", "pipe:3", "-metadata", "comment=udp://198.51.100.7:1", "-f", "matroska", "pipe:1"]).isRefused)
  }

  @Test func optionsThatReachElsewhereAreRefused() {
    let options: [[String]] = [
      ["-http_proxy", "http://evil.example:8080"], ["-listen", "1"], ["-local_port", "5000"], ["-local_addr", "0.0.0.0"], ["-vstats_file", "/tmp/v"],
      ["-vstats"], ["-sdp_file", "/tmp/s"], ["-report"], ["-progress", "tcp://198.51.100.7:1"], ["-progress", "/tmp/p"], ["-/filter_complex", "/tmp/graph"],
      ["-filter_complex_script", "/tmp/graph"], ["-filter_script:v", "/tmp/graph"], ["-dump_attachment:t", "/tmp/a"], ["-passlogfile", "/tmp/p"],
      ["-stats_enc_pre", "tcp://198.51.100.7:1"], ["-sources", "pulse"], ["-init_hw_device", "vaapi=gpu:/dev/dri/renderD128"], ["-fpre", "/tmp/p"],
      ["-vf", "movie=tcp\\\\://198.51.100.7\\\\:80[a];[in][a]overlay"], ["-filter_complex", "amovie=https\\\\://a.example/s.mp3"], ["-af", "azmq"],
      ["-vf", "subtitles=/etc/passwd"], ["-lavfi", "sendcmd=f=/tmp/c,drawtext"], ["-filter:v", "zmq=bind_address=tcp\\\\://*\\\\:5555"],
      ["-af", "ladspa=file=/tmp/x.so"], ["-vf", "frei0r=filter_name=x"], ["-vf", "metadata=mode=print:file=tcp\\\\://198.51.100.7\\\\:1"],
      // FFmpeg takes "\" and "'" out of a filter's name, and FFmpeg 7 reads an option's value from the file after a "/".
      ["-vf", "mov\\ie=/tmp/x.mkv[a];[in][a]overlay"], ["-vf", "'mo''vie'=x.mkv[a];[in][a]overlay"], ["-vf", "scale=/w=/tmp/width"],
      ["-vf", "ssim=stats_file=/var/lib/swirl/x"], ["-vf", "drawtext=textfile=/etc/hostname"],
    ]
    for option in options {
      #expect(Self.guarded(["-i", "pipe:3"] + option + ["-f", "matroska", "pipe:1"]).isRefused, "\(option)")
    }
    #expect(Self.guarded(["-i", "pipe:3", "-listen", "1", "pipe:1"]) == .refused("Its option -listen isn't allowed here."))
    #expect(!Self.guarded(["-i", "pipe:3", "-progress", "pipe:2", "-f", "matroska", "pipe:1"]).isRefused)
    #expect(!Self.guarded(["-i", "pipe:3", "-vf", "scale=-2:min(1080\\,ih)", "-f", "matroska", "pipe:1"]).isRefused)
    // Formats that read devices, other programs or addresses nobody checked.
    for format in ["lavfi", "x11grab", "v4l2", "pulse", "alsa", "kmsgrab", "rtsp", "sdp", "fbdev", "avisynth", "vapoursynth"] {
      #expect(Self.guarded(["-f", format, "-i", "pipe:3", "pipe:1"]).isRefused, "\(format)")
    }
    #expect(Self.guarded(["-i"]) == .refused("An input is missing its name."))
    #expect(Self.guarded(["-i", "-", "pipe:1"]) == .runs(["ffmpeg", "-protocol_whitelist", "pipe,fd", "-i", "-", "pipe:1"], network: SWIRL_GUARD_NO_NETWORK))
  }

  @Test func theWebAndThisDeviceAreNeverMixed() {
    #expect(Self.guarded(["-i", "http://127.0.0.1:8000/a.mkv", "-i", "https://a.example/b.mp4", "pipe:1"], address: "localhost:8000").isRefused)
    #expect(Self.guarded(["-i", "https://a.example/b.mp4", "-i", "http://127.0.0.1:41000/a.mkv", "pipe:1"], proxy: Self.relay).isRefused)
  }

  @Test func itsVariablesAreOnlySwirlsOwn() throws {
    for proxy in [
      "http://evil.example:8080", "http://u:p@127.0.0.1:0", "http://u:p@127.0.0.1:99999", "socks5h://u:p@127.0.0.1:41000", "http://u:p@127.0.0.1:41000/x",
      "http://127.0.0.1:41000@evil.example:80", "http://u:p@127.0.0.2:41000", "http://u:p@localhost:41000", "https://u:p@127.0.0.1:41000",
      "http://evil.example/x@127.0.0.1:41000", "http://evil.example?x@127.0.0.1:41000",
    ] {
      #expect(Self.guarded(["-version"], proxy: proxy) == .refused("Its proxy isn't Swirl's relay on this device."), "\(proxy)")
    }
    #expect(!Self.guarded(["-version"], proxy: Self.relay + "/").isRefused)
    for address in ["evil.example:80", "localhost:", "localhost:80x", "localhost:0", "localhost:70000", "127.0.0.1:80"] {
      #expect(Self.guarded(["-version"], address: address) == .refused("SWIRL_ADDRESS isn't localhost:<port>."), "\(address)")
    }
    #expect(Self.guarded(["-version"], proxy: Self.relay, address: "localhost:9") == .refused("SWIRL_ADDRESS isn't Swirl's relay."))
    let folder = try Self.folder()
    defer { try? FileManager.default.removeItem(atPath: folder) }
    for path in ["relative/folder", "/", folder + "/Film.meta", folder + "/missing"] {
      #expect(Self.guarded(["-version"], folder: path) == .refused("SWIRL_FOLDER isn't a folder it can use."), "\(path)")
    }
  }

  @Test func onlyLocalhostItselfAndLoopbackNumbersAreThisDevice() {
    for url in [
      "http://localhost/", "http://localhost:8000/x", "http://LOCALHOST/", "http://127.0.0.1/", "http://127.1.2.3:9/", "http://[::1]:80/", "http://[::ffff:127.0.0.1]/",
      "http://evil.example@127.0.0.1/", "http:/localhost/x", "http:localhost", "https://user:pw@localhost:443/",
    ] {
      #expect(swirl_guard_is_this_device(url) == 1, "\(url)")
    }
    for url in [
      "http://evil.localhost/", "http://localhost./", "http://localhost.evil.example/", "http://0x7f.0.0.1/", "http://2130706433/", "http://127.1/",
      "http://0177.0.0.1/", "http://127.0.0.1.evil.example/", "http://127.0.0.1@evil.example/", "http://localhost%2eevil.example/", "http://0.0.0.0/", "http://[::]/",
      "http://[fe80::1%25lo]/", "http:///", "http://", "localhost", "http://[::1/",
    ] {
      #expect(swirl_guard_is_this_device(url) == 0, "\(url)")
    }
  }
}
#endif
