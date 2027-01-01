// Swirl Server's guard for FFmpeg and QuickJS, which take apart files and run scripts that come from anyone. On a Mac,
// sandbox-exec does this (Scripts/media-tools); on Linux, this program stands in for both tools (Server/package.sh builds it
// with SWIRL_TOOL_GUARD_MAIN) and starts the real one with only what its work needs:
//
// - FFmpeg's command line is checked first, the way FFmpeg itself reads it. Inputs from the web are http and https only, each
//   through Swirl's relay, which goes the person's route; everything else that reaches the network is refused. Every
//   input gets a list of the protocols it may lead to (-protocol_whitelist), which keeps a playlist's parts to the web's own,
//   but those can still name another host. From Linux 6.7 on, Landlock then lets TCP reach only the relay's port; before
//   that, a hostile playlist can connect elsewhere by itself (Docs/SECURITY-MODEL.md).
//   Only the exact name localhost and loopback addresses by their number are this device, never *.localhost.
// - Then the kernel's limits, each where the kernel has it: no new privileges, Landlock (files: the system's to read, the
//   run's own folder to write; on ABI 4 and later, TCP only to the one port it needs), a seccomp filter (no UDP, raw, packet,
//   netlink or Unix sockets, no io_uring, no namespaces, no tracing and no signals to others), a network namespace without
//   any network for runs that need none, and resource limits. `--swirl-isolation` says which of them this system allows.
// - yt-dlp (as tools/ytdlp) gets the same limits with a policy of its own: the system's files and its own program to read,
//   only a folder of its own, the download's and the cache to write, TCP only to the relay, signals only to processes by
//   their number, never to its engine, and limits on processor time and processes (start_ytdlp below).
//
// The library half (CLinux) has the checks of the command line and yt-dlp's policy, for the tests (MediaKitTests/ToolGuardTests.swift).
#define _GNU_SOURCE
#include "ToolGuard.h"

#include <arpa/inet.h>
#include <errno.h>
#include <limits.h>
#include <netinet/in.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <unistd.h>

// What url_find_protocol takes for a protocol's name.
#define SCHEME_CHARACTERS "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789+-."

// What each kind of input may lead to. The web goes through the relay: https as tls over its CONNECT (httpproxy), http to it
// directly; crypto is HLS with a key. This device is only plain http, and only kinds of files that hold films and songs, the
// same as MediaShape.formats, so that nothing it reads leads further.
static const char web_protocols[] = "http,https,tls,tcp,httpproxy,crypto,data";
static const char local_protocols[] = "http,tcp";
static const char file_protocols[] = "file,data";
static const char pipe_protocols[] = "pipe,fd";
static const char data_protocols[] = "data";
static const char local_formats[] =
  "matroska,webm,mov,mp4,m4a,3gp,3g2,mj2,avi,asf,asf_o,flv,live_flv,mpegts,mpeg,mpegvideo,m4v,h264,hevc,av1,obu,ivf,vc1,ogg,mp3,aac,ac3,eac3,"
  "dts,dtshd,truehd,flac,wav,w64,aiff,caf,au,amr,ape,tta,wv,tak,mpc,mpc8,rm,dv,mjpeg,mxf,nut,gif,xwma";

// FFmpeg's own options that take no value, from 4.4 to 8.0 (fftools/ffmpeg_opt.c and opt_common.h). Every other option takes
// one, as all options of formats, codecs and protocols do, and "no" before one of these is its opposite, such as -nostdin.
static const char *const flags[] = {
  "accurate_seek", "an", "auto_conversion_filters", "autorotate", "autoscale", "benchmark", "benchmark_all", "bitexact", "copy_unknown",
  "copyinkf", "copyts", "debug_ts", "deinterlace", "display_hflip", "display_vflip", "dn", "dump", "find_stream_info", "fix_sub_duration",
  "fix_sub_duration_heartbeat", "force_fps", "hex", "hide_banner", "ignore_unknown", "intra", "n", "override_ffserver", "print_graphs",
  "psnr", "qphist", "re", "recast_media", "report", "same_quant", "sameq", "shortest", "sn", "start_at_zero", "stats", "stdin", "vn",
  "vstats", "xerror", "y", NULL,
};

// Options that read or write somewhere that can't be checked here, reach devices, listen, or choose another proxy. Neither
// Swirl nor yt-dlp uses them.
static const char *const refused_options[] = {
  "apre", "dump_attachment", "filter_complex_script", "filter_hw_device", "filter_script", "fpre", "http_proxy", "hwaccel_device",
  "init_hw_device", "listen", "local_addr", "local_port", "passlogfile", "pre", "print_graphs_file", "qsv_device", "report", "sdp_file",
  "sinks", "sources", "spre", "stats_enc_post", "stats_enc_pre", "stats_mux_pre", "vaapi_device", "vpre", "vstats", "vstats_file", NULL,
};

// Formats that read devices, other programs or the network by themselves, or that lead to addresses nobody checked.
static const char *const refused_input_formats[] = {
  "alsa", "android_camera", "avfoundation", "avisynth", "bktr", "decklink", "dshow", "dv1394", "fbdev", "gdigrab", "iec61883", "jack",
  "kmsgrab", "lavfi", "libcdio", "libdc1394", "openal", "oss", "pulse", "rtp", "rtsp", "sap", "sdp", "sndio", "v4l2", "vapoursynth",
  "vfwcap", "video4linux2", "x11grab", "xcbgrab", NULL,
};

// Formats that write to devices or the network, or to more files and addresses than the one that's named.
static const char *const refused_output_formats[] = {
  "alsa", "audiotoolbox", "caca", "dash", "decklink", "fbdev", "fifo", "fifo_test", "hds", "hls", "jack", "openal", "opengl", "oss", "pulse",
  "rtp", "rtp_mpegts", "rtsp", "sap", "sdl", "sdl2", "segment", "smoothstreaming", "sndio", "ssegment", "stream_segment", "tee", "v4l2",
  "video4linux2", "webm_chunk", "webm_dash_manifest", "whip", "xv", NULL,
};

// Filters that open addresses or files of their own, read or write files that are named in their options, load code or
// models, listen, or send commands to other filters.
static const char *const refused_filters[] = {
  "ametadata", "amovie", "arnndn", "asendcmd", "asr", "ass", "azmq", "coreimage", "coreimagesrc", "cover_rect", "derain", "deshake",
  "dnn_classify", "dnn_detect", "dnn_processing", "drawtext", "find_rect", "firequalizer", "frei0r", "frei0r_src", "ladspa", "libplacebo",
  "libvmaf", "lut1d", "lut3d", "lv2", "metadata", "movie", "nnedi", "ocr", "openclsrc", "program_opencl", "psnr", "removelogo", "sendcmd",
  "signature", "sofalizer", "sr", "ssim", "subtitles", "vidstabdetect", "vidstabtransform", "vmafmotion", "whisper", "xpsnr", "zmq", NULL,
};

static int refuse(char *why, size_t size, const char *format, ...) __attribute__((format(printf, 3, 4)));
static int refuse(char *why, size_t size, const char *format, ...) {
  va_list list;
  va_start(list, format);
  if (size) vsnprintf(why, size, format, list);
  va_end(list);
  return -1;
}

static int listed(const char *const *list, const char *name) {
  for (; *list; list++) {
    if (!strcmp(*list, name)) return 1;
  }
  return 0;
}

// The protocol FFmpeg picks for a name, as url_find_protocol does: the characters of a scheme up to a colon, "subfile" for its
// own form, and a file otherwise. Empty when that name is too long to be one FFmpeg has.
static void protocol_of(const char *url, char *protocol, size_t size) {
  size_t length = strspn(url, SCHEME_CHARACTERS);
  if (url[length] == ':') {
    if (length >= size) length = 0;
    memcpy(protocol, url, length);
    protocol[length] = 0;
  } else if (!strncmp(url, "subfile,", 8) && strchr(url + 8, ':')) {
    snprintf(protocol, size, "subfile");
  } else {
    snprintf(protocol, size, "file");
  }
}

// The host and port of an address as av_url_split reads it: after the protocol and at most two slashes, up to the first of
// "/?#", after the last "@" before that, in brackets or up to a colon. 0 without a host, or with one longer than `size`.
static int host_of(const char *url, char *host, size_t size, int *port) {
  *port = -1;
  host[0] = 0;
  const char *start = strchr(url, ':');
  if (!start) return 0;
  start++;
  if (*start == '/') start++;
  if (*start == '/') start++;
  const char *end = start + strcspn(start, "/?#"), *at, *bracket, *colon;
  if (end == start) return 0;
  while ((at = strchr(start, '@')) && at < end) start = at + 1;
  const char *last = end;
  if (*start == '[' && (bracket = strchr(start, ']')) && bracket < end) {
    if (bracket[1] == ':') *port = atoi(bracket + 2);
    start++;
    last = bracket;
  } else if ((colon = strchr(start, ':')) && colon < end) {
    *port = atoi(colon + 1);
    last = colon;
  }
  size_t length = (size_t)(last - start);
  if (length == 0 || length >= size) return 0;
  memcpy(host, start, length);
  host[length] = 0;
  return 1;
}

static int is_loopback(const char *host) {
  if (!strcasecmp(host, "localhost")) return 1;
  struct in_addr v4;
  struct in6_addr v6;
  if (inet_pton(AF_INET, host, &v4) == 1) return (ntohl(v4.s_addr) >> 24) == 127;
  if (inet_pton(AF_INET6, host, &v6) == 1) return IN6_IS_ADDR_LOOPBACK(&v6) || (IN6_IS_ADDR_V4MAPPED(&v6) && v6.s6_addr[12] == 127);
  return 0;
}

int swirl_guard_is_this_device(const char *url) {
  char host[256];
  int port;
  return host_of(url, host, sizeof host, &port) && is_loopback(host);
}

// Swirl's relay as yt-dlp passes it on, http://name:password@127.0.0.1:port, as sandbox.c reads it on Android. 0 otherwise.
static int relay_port(const char *proxy) {
  if (strncmp(proxy, "http://", 7)) return 0;
  const char *host = strrchr(proxy, '@');
  host = host ? host + 1 : proxy + 7;
  // FFmpeg takes the host after the last "@" before the first of "/?#", so an "@" after a path would leave it another one.
  if ((size_t)(host - proxy - 7) > strcspn(proxy + 7, "/?#")) return 0;
  if (strncmp(host, "127.0.0.1:", 10)) return 0;
  char *end;
  long port = strtol(host + 10, &end, 10);
  if (end == host + 10 || (*end && strcmp(end, "/")) || port < 1 || port > 65535) return 0;
  return (int)port;
}

int swirl_guard_policy_from(const char *http_proxy, const char *address, const char *folder, swirl_guard_policy *policy, char *folder_buffer,
                            size_t folder_size, char *why, size_t why_size) {
  memset(policy, 0, sizeof *policy);
  if (http_proxy && *http_proxy) {
    int port = relay_port(http_proxy);
    if (!port) return refuse(why, why_size, "Its proxy isn't Swirl's relay on this device.");
    policy->proxy = http_proxy;
    policy->relay_port = port;
  }
  if (address && *address) {
    char *end = NULL;
    long port = strncmp(address, "localhost:", 10) ? 0 : strtol(address + 10, &end, 10);
    if (port < 1 || port > 65535 || end == address + 10 || *end) return refuse(why, why_size, "SWIRL_ADDRESS isn't localhost:<port>.");
    // From the web, it's the relay's own address, as on a Mac.
    if (policy->relay_port && port != policy->relay_port) return refuse(why, why_size, "SWIRL_ADDRESS isn't Swirl's relay.");
    if (!policy->relay_port) policy->local_port = (int)port;
  }
  if (folder && *folder) {
    char *full = folder[0] == '/' ? realpath(folder, NULL) : NULL;
    struct stat status;
    int isFine = full && strcmp(full, "/") && strlen(full) < folder_size && !stat(full, &status) && S_ISDIR(status.st_mode);
    if (isFine) memcpy(folder_buffer, full, strlen(full) + 1);
    free(full);
    if (!isFine) return refuse(why, why_size, "SWIRL_FOLDER isn't a folder it can use.");
    policy->folder = folder_buffer;
  }
  return 0;
}

// A name that FFmpeg opens as a file, as a full path: without "file:", and from the current folder when it isn't full.
static int full_path(const char *name, char *path, size_t size) {
  if (!strncmp(name, "file:", 5)) name += 5;
  if (!*name) return -1;
  if (name[0] == '/') return snprintf(path, size, "%s", name) < (int)size ? 0 : -1;
  char here[PATH_MAX];
  if (!getcwd(here, sizeof here)) return -1;
  return snprintf(path, size, "%s/%s", here, name) < (int)size ? 0 : -1;
}

// Whether a full path without links is the folder or in it.
static int within(const char *folder, const char *path) {
  size_t length = strlen(folder);
  return !strncmp(path, folder, length) && (path[length] == '/' || path[length] == 0);
}

// A file it reads, which has to be in its folder.
static int readable(const char *name, const swirl_guard_policy *policy, char *why, size_t size) {
  if (!policy->folder) return refuse(why, size, "It may only read the pipes it's handed here.");
  char path[PATH_MAX];
  char *real = full_path(name, path, sizeof path) ? NULL : realpath(path, NULL);
  struct stat status;
  int isFine = real && within(policy->folder, real) && !stat(real, &status) && S_ISREG(status.st_mode);
  free(real);
  return isFine ? 0 : refuse(why, size, "It may only read files of its own download here.");
}

// A file it writes, which has to be in its folder, and not a link that leads out of it.
static int writable(const char *name, const swirl_guard_policy *policy, char *why, size_t size) {
  char path[PATH_MAX];
  if (full_path(name, path, sizeof path)) return refuse(why, size, "It may only write into its own folder here.");
  if (!strcmp(path, "/dev/null")) return 0;
  if (!policy->folder) return refuse(why, size, "It may only write to the pipes it's handed here.");
  char *slash = strrchr(path, '/');
  const char *leaf = slash + 1;
  if (!*leaf || !strcmp(leaf, ".") || !strcmp(leaf, "..")) return refuse(why, size, "It may only write files into its own folder here.");
  struct stat status;
  if (!lstat(path, &status) && !S_ISREG(status.st_mode)) return refuse(why, size, "It may only write files into its own folder here.");
  *slash = 0;
  char *parent = realpath(path[0] ? path : "/", NULL);
  int isFine = parent && within(policy->folder, parent);
  free(parent);
  return isFine ? 0 : refuse(why, size, "It may only write into its own folder here.");
}

static int is_pipe(const char *name, const char *protocol) { return !strcmp(name, "-") || !strcmp(protocol, "pipe") || !strcmp(protocol, "fd"); }

static int check_output(const char *name, const char *format, const swirl_guard_policy *policy, char *why, size_t size) {
  if (format && listed(refused_output_formats, format)) return refuse(why, size, "It doesn't write the format %.40s here.", format);
  char protocol[128];
  protocol_of(name, protocol, sizeof protocol);
  if (is_pipe(name, protocol)) return 0;
  if (strcmp(protocol, "file")) return refuse(why, size, "It doesn't write to %.40s here, only into its own folder.", protocol);
  return writable(name, policy, why, size);
}

static int is_word_character(char c) { return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_'; }

// Filters by their names: what's made of letters, digits and "_" in the description and could name one. FFmpeg's parser takes
// "\" and "'" away first, so "mov\ie" and "'mo''vie'" are movie too. A "/" before an option's name has FFmpeg 7 read its value
// from a file, which nobody could check here.
static int check_filters(const char *graph, char *why, size_t size) {
  char name[32];
  size_t length = 0;
  char previous = '=';
  for (const char *cursor = graph;; cursor++) {
    char c = *cursor;
    if (c == '\\' || c == '\'') continue;
    if (c && is_word_character(c)) {
      if (length < sizeof name) name[length] = c;
      length++;
      previous = c;
      continue;
    }
    if (length > 0 && length < sizeof name) {
      name[length] = 0;
      if (listed(refused_filters, name)) return refuse(why, size, "Its filter %s isn't allowed here.", name);
    }
    length = 0;
    if (!c) return 0;
    if (c == '/' && (previous == '=' || previous == ':')) return refuse(why, size, "Its filters only take options from its command line here.");
    if (c != ' ' && c != '\t' && c != '\n' && c != '\r') previous = c;
  }
}

int swirl_guard_ffmpeg_arguments(int count, const char *const *arguments, const swirl_guard_policy *policy, const char **result, int capacity,
                                 int *network, char *why, size_t why_size) {
  int used = 0, dashdash = -2;
  const char *format = NULL;
  *network = SWIRL_GUARD_NO_NETWORK;
#define PUT(value)                                                                          \
  do {                                                                                      \
    if (used == capacity) return refuse(why, why_size, "It has too many arguments.");       \
    result[used++] = (value);                                                               \
  } while (0)
  if (count < 1) return refuse(why, why_size, "It has no arguments.");
  PUT(arguments[0]);
  for (int index = 1; index < count; index++) {
    const char *argument = arguments[index];
    // The same order as FFmpeg's split_commandline: "--", then names of outputs, then -i, then options.
    if (!strcmp(argument, "--")) {
      dashdash = index + 1;
      PUT(argument);
      continue;
    }
    if (argument[0] != '-' || !argument[1] || index == dashdash) {
      if (check_output(argument, format, policy, why, why_size)) return -1;
      format = NULL;
      PUT(argument);
      continue;
    }
    const char *option = argument + 1;
    // FFmpeg 7 reads the value of "-/name" from a file, which nobody could check here.
    if (option[0] == '/') return refuse(why, why_size, "It only takes options from its command line here.");
    char name[64];
    size_t length = strcspn(option, ":");
    if (length >= sizeof name) length = sizeof name - 1;
    memcpy(name, option, length);
    name[length] = 0;

    if (!strcmp(option, "i")) {
      if (index + 1 == count) return refuse(why, why_size, "An input is missing its name.");
      const char *input = arguments[++index];
      char protocol[128];
      protocol_of(input, protocol, sizeof protocol);
      if (format && listed(refused_input_formats, format)) return refuse(why, why_size, "It doesn't read the format %.40s here.", format);
      format = NULL;
      const char *protocols, *formats = NULL, *proxy = NULL;
      if (is_pipe(input, protocol)) {
        protocols = pipe_protocols;
      } else if (!strcmp(protocol, "data")) {
        protocols = data_protocols;
      } else if (!strcmp(protocol, "file")) {
        if (readable(input, policy, why, why_size)) return -1;
        protocols = file_protocols;
      } else if (!strcmp(protocol, "http") || !strcmp(protocol, "https")) {
        char host[256];
        int port;
        if (!host_of(input, host, sizeof host, &port)) return refuse(why, why_size, "An address from the web has no host.");
        int wanted;
        if (is_loopback(host)) {
          if (port < 0) port = strcmp(protocol, "https") ? 80 : 443;
          // Only the one address Swirl serves on this device, and only when it's the one Swirl asked for.
          if (!policy->local_port || port != policy->local_port || strcmp(protocol, "http")) {
            return refuse(why, why_size, "Video and audio from the web don't read from this device.");
          }
          wanted = SWIRL_GUARD_LOCAL;
          protocols = local_protocols;
          formats = local_formats;
        } else {
          if (!policy->relay_port || !policy->proxy) return refuse(why, why_size, "Video and audio only go out through Swirl's relay.");
          wanted = SWIRL_GUARD_RELAY;
          protocols = web_protocols;
          proxy = policy->proxy;
        }
        if (*network != SWIRL_GUARD_NO_NETWORK && *network != wanted) {
          return refuse(why, why_size, "One run reads either from the web or from this device.");
        }
        *network = wanted;
      } else {
        return refuse(why, why_size, "Swirl's relay can't carry %.40s: only http and https go out.", protocol[0] ? protocol : "this");
      }
      // Right before the input, so that they're its own and come after anything it was given.
      PUT("-protocol_whitelist");
      PUT(protocols);
      if (formats) {
        PUT("-format_whitelist");
        PUT(formats);
      }
      if (proxy) {
        PUT("-http_proxy");
        PUT(proxy);
      }
      PUT(argument);
      PUT(input);
      continue;
    }
    if (listed(refused_options, name)) return refuse(why, why_size, "Its option -%s isn't allowed here.", name);
    if (listed(flags, name) || (!strncmp(name, "no", 2) && listed(flags, name + 2))) {
      PUT(argument);
      continue;
    }
    // Everything else takes a value. Without one, FFmpeg says what's wrong.
    if (index + 1 == count) {
      PUT(argument);
      continue;
    }
    const char *value = arguments[++index];
    if (!strcmp(name, "f")) {
      format = value;
    } else if (!strcmp(name, "progress")) {
      char protocol[128];
      protocol_of(value, protocol, sizeof protocol);
      if (!is_pipe(value, protocol)) return refuse(why, why_size, "It may only report its progress to a pipe here.");
    } else if (!strcmp(name, "attach")) {
      if (readable(value, policy, why, why_size)) return -1;
    } else if (!strcmp(name, "vf") || !strcmp(name, "af") || !strcmp(name, "filter") || !strcmp(name, "filter_complex") || !strcmp(name, "lavfi")) {
      if (check_filters(value, why, why_size)) return -1;
    }
    PUT(argument);
    PUT(value);
  }
#undef PUT
  return used;
}

// yt-dlp's own build for this processor (MediaTools.build): the only program the guard starts as yt-dlp.
#if defined(__aarch64__)
static const char ytdlp_build[] = "yt-dlp_linux_aarch64";
#else
static const char ytdlp_build[] = "yt-dlp_linux";
#endif

// A full path without links, copied into `storage`, when it's a folder or a regular file as asked, and not "/". NULL otherwise.
static const char *kept_path(const char *path, int isFolder, char **storage, size_t *left) {
  if (!path || path[0] != '/') return NULL;
  char *full = realpath(path, NULL);
  struct stat status;
  size_t length = full ? strlen(full) : 0;
  int isFine = full && strcmp(full, "/") && length < *left && !stat(full, &status) && (isFolder ? S_ISDIR(status.st_mode) : S_ISREG(status.st_mode));
  const char *kept = NULL;
  if (isFine) {
    memcpy(*storage, full, length + 1);
    kept = *storage;
    *storage += length + 1;
    *left -= length + 1;
  }
  free(full);
  return kept;
}

int swirl_guard_ytdlp_policy_from(const char *http_proxy, const char *program, const char *scratch, const char *folder, const char *cache,
                                  const char *input, const char *seconds, swirl_guard_ytdlp_policy *policy, char *storage, size_t storage_size,
                                  char *why, size_t why_size) {
  memset(policy, 0, sizeof *policy);
  char *cursor = storage;
  size_t left = storage_size;
  int port = http_proxy ? relay_port(http_proxy) : 0;
  if (!port) return refuse(why, why_size, "yt-dlp only goes out through Swirl's relay.");
  policy->proxy = http_proxy;
  policy->relay_port = port;
  policy->program = kept_path(program, 0, &cursor, &left);
  const char *leaf = policy->program ? strrchr(policy->program, '/') + 1 : "";
  if (!policy->program || strcmp(leaf, ytdlp_build) || access(policy->program, X_OK)) {
    return refuse(why, why_size, "It only starts yt-dlp's own build, %s.", ytdlp_build);
  }
  policy->scratch = kept_path(scratch, 1, &cursor, &left);
  if (!policy->scratch) return refuse(why, why_size, "SWIRL_SCRATCH isn't a folder it can use.");
  if (folder && *folder && !(policy->folder = kept_path(folder, 1, &cursor, &left))) return refuse(why, why_size, "SWIRL_FOLDER isn't a folder it can use.");
  if (cache && *cache && !(policy->cache = kept_path(cache, 1, &cursor, &left))) return refuse(why, why_size, "SWIRL_CACHE isn't a folder it can use.");
  if (input && *input && !(policy->input = kept_path(input, 0, &cursor, &left))) return refuse(why, why_size, "SWIRL_READ isn't a file it can read.");
  policy->seconds = SWIRL_GUARD_YTDLP_SECONDS;
  if (seconds && *seconds) {
    char *end;
    long value = strtol(seconds, &end, 10);
    if (*end || end == seconds || value < 1 || value > SWIRL_GUARD_YTDLP_SECONDS) return refuse(why, why_size, "SWIRL_TIME isn't a time it may have.");
    policy->seconds = value;
  }
  return 0;
}

// What yt-dlp keeps of what it's started with: the relay, which it hands on to FFmpeg; what Swirl's guard for FFmpeg reads
// from there; and the language. Nothing else of the engine's, such as where its library or its keys are.
static const char *const ytdlp_variables[] = {
  "http_proxy", "https_proxy", "all_proxy", "HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY", "SWIRL_ADDRESS", "SWIRL_SECURE", "SWIRL_FOLDER", "LANG", "TZ",
  "PYTHONUTF8", NULL,
};

int swirl_guard_ytdlp_environment(const char *const *environment, const swirl_guard_ytdlp_policy *policy, const char **result, int capacity,
                                  char *storage, size_t storage_size) {
  int used = 0;
  char *cursor = storage;
  size_t left = storage_size;
  // Its own folder is its home and where it unpacks itself.
  const char *own[] = {"PATH=/usr/bin:/bin", "HOME=", "TMPDIR="};
  for (size_t index = 0; index < sizeof own / sizeof *own; index++) {
    int length = snprintf(cursor, left, "%s%s", own[index], index ? policy->scratch : "");
    if (length < 0 || (size_t)length >= left || used >= capacity - 1) return -1;
    result[used++] = cursor;
    cursor += length + 1;
    left -= (size_t)length + 1;
  }
  for (const char *const *item = environment; item && *item; item++) {
    const char *equals = strchr(*item, '=');
    if (!equals) continue;
    size_t length = (size_t)(equals - *item);
    const char *value = equals + 1;
    int isKept = 0;
    for (const char *const *name = ytdlp_variables; *name && !isKept; name++) isKept = strlen(*name) == length && !strncmp(*name, *item, length);
    if (!isKept) continue;
    // Every proxy is the relay. A folder is the download's own, which the policy has checked.
    if (length >= 6 && !strncasecmp(*item + length - 6, "_proxy", 6) && (!policy->proxy || strcmp(value, policy->proxy))) continue;
    if (!strncmp(*item, "SWIRL_FOLDER=", 13) && !policy->folder) continue;
    if (strlen(value) > 1024) continue;
    if (used >= capacity - 1) return -1;
    result[used++] = *item;
  }
  result[used] = NULL;
  return used;
}

#ifdef SWIRL_TOOL_GUARD_MAIN
// The program: the kernel's limits, then the real tool. Only here, so that the library has no `main`.
#include <elf.h>
#include <dirent.h>
#include <fcntl.h>
#include <linux/audit.h>
#include <linux/filter.h>
#include <linux/seccomp.h>
#include <sched.h>
#include <stddef.h>
#include <sys/prctl.h>
#include <sys/resource.h>
#include <sys/syscall.h>

#if defined(__x86_64__)
#define NATIVE_ARCHITECTURE AUDIT_ARCH_X86_64
#elif defined(__aarch64__)
#define NATIVE_ARCHITECTURE AUDIT_ARCH_AARCH64
#else
#error "Swirl Server is built for x86_64 and arm64."
#endif

#ifndef SECCOMP_RET_KILL_PROCESS
#define SECCOMP_RET_KILL_PROCESS 0x80000000U
#endif
// Calls newer than some C libraries' headers. They have the same numbers on both processors.
#ifndef __NR_pidfd_send_signal
#define __NR_pidfd_send_signal 424
#endif
#ifndef __NR_io_uring_setup
#define __NR_io_uring_setup 425
#endif
#ifndef __NR_io_uring_enter
#define __NR_io_uring_enter 426
#endif
#ifndef __NR_io_uring_register
#define __NR_io_uring_register 427
#endif
#ifndef __NR_pidfd_open
#define __NR_pidfd_open 434
#endif
#ifndef __NR_clone3
#define __NR_clone3 435
#endif
#ifndef __NR_pidfd_getfd
#define __NR_pidfd_getfd 438
#endif
#ifndef __NR_landlock_create_ruleset
#define __NR_landlock_create_ruleset 444
#endif
#ifndef __NR_landlock_add_rule
#define __NR_landlock_add_rule 445
#endif
#ifndef __NR_landlock_restrict_self
#define __NR_landlock_restrict_self 446
#endif

// Landlock's interface (linux/landlock.h), written out because the headers that Swirl Server is built with are older than its
// later versions. The kernel says which version it has, and only gets what that version knows.
struct landlock_attributes {
  uint64_t handled_access_fs;
  uint64_t handled_access_net;
  uint64_t scoped;
};
struct landlock_path_rule {
  uint64_t allowed_access;
  int32_t parent_fd;
} __attribute__((packed));
struct landlock_port_rule {
  uint64_t allowed_access;
  uint64_t port;
};
#define LANDLOCK_VERSION_QUERY (1U << 0)
#define LANDLOCK_RULE_PATH 1
#define LANDLOCK_RULE_PORT 2
#define FS_EXECUTE (1ULL << 0)
#define FS_WRITE_FILE (1ULL << 1)
#define FS_READ_FILE (1ULL << 2)
#define FS_READ_DIR (1ULL << 3)
#define FS_REMOVE_DIR (1ULL << 4)
#define FS_REMOVE_FILE (1ULL << 5)
#define FS_MAKE_DIR (1ULL << 7)
#define FS_MAKE_REG (1ULL << 8)
#define FS_MAKE_SYM (1ULL << 12)
#define FS_REFER (1ULL << 13)
#define FS_TRUNCATE (1ULL << 14)
#define FS_IOCTL_DEV (1ULL << 15)
// What a rule for a file rather than a folder may hold.
#define FS_FILE_RIGHTS (FS_EXECUTE | FS_WRITE_FILE | FS_READ_FILE | FS_TRUNCATE | FS_IOCTL_DEV)
#define NET_BIND_TCP (1ULL << 0)
#define NET_CONNECT_TCP (1ULL << 1)
#define SCOPE_ABSTRACT_UNIX_SOCKET (1ULL << 0)
#define SCOPE_SIGNAL (1ULL << 1)

// What a run may reach, besides the system's files, which it may read.
struct limits {
  // SWIRL_GUARD_NO_NETWORK, or the one port on this device it may connect to.
  int network;
  int port;
  // Read and write, or NULL.
  const char *folder;
  // One more file to read, or NULL: QuickJS's script.
  const char *script;
  // What it may execute: the tool and the program that loads it, or NULL.
  const char *tool;
  const char *loader;
  // For yt-dlp only: two more folders to read and write (the download's and the cache), the programs it may start with
  // what loads them, whether it may signal the programs it started, and its processor time and processes. Empty for the others.
  const char *folders[2];
  const char *programs[16];
  int signals_children;
  rlim_t seconds;
  long processes;
};

// What the kernel allowed, for `--swirl-isolation`.
struct outcome {
  int landlock;
  int seccomp;
  int network_namespace;
  int namespace_error;
};

// The system's files a tool needs to start and to check certificates: programs, libraries, certificates and a few settings of
// the system's own, and nothing of anyone's: no transfers, keys or settings of Swirl's.
static const char *const system_files[] = {
  "/usr", "/lib", "/lib64", "/lib32", "/libx32", "/bin", "/etc/ld.so.cache", "/etc/ld.so.conf", "/etc/ld.so.conf.d", "/etc/ssl", "/etc/pki",
  "/etc/ca-certificates", "/etc/gnutls", "/etc/crypto-policies", "/etc/localtime", "/etc/hosts", "/etc/nsswitch.conf", "/etc/host.conf",
  "/etc/gai.conf", "/proc/self", "/proc/cpuinfo", "/proc/meminfo", "/sys/devices/system/cpu", "/sys/devices/system/node", "/dev/zero",
  "/dev/random", "/dev/urandom", NULL,
};

static const char *tool_name = "ffmpeg";

static int fail(const char *message) {
  fprintf(stderr, "%s: %s\n", tool_name, message);
  return 1;
}

static void lower(int resource, rlim_t value) {
  struct rlimit limit;
  if (getrlimit(resource, &limit)) return;
  if (limit.rlim_max > value) limit.rlim_max = value;
  if (limit.rlim_cur > limit.rlim_max) limit.rlim_cur = limit.rlim_max;
  (void)setrlimit(resource, &limit);
}

static void write_file(const char *path, const char *text) {
  int fd = open(path, O_WRONLY | O_CLOEXEC);
  if (fd < 0) return;
  (void)!write(fd, text, strlen(text));
  close(fd);
}

// A rule for one path, or nothing when it isn't there. -1 with errno when the kernel refused it.
static int allow(int ruleset, const char *path, uint64_t access, uint64_t handled) {
  int fd = open(path, O_PATH | O_CLOEXEC);
  // What isn't there, or can't be opened, is left out: that only takes rights away.
  if (fd < 0) return 0;
  struct stat status;
  uint64_t allowed = access & handled;
  if (fstat(fd, &status)) {
    allowed = 0;
  } else if (!S_ISDIR(status.st_mode)) {
    allowed &= FS_FILE_RIGHTS;
  }
  struct landlock_path_rule rule = {.allowed_access = allowed, .parent_fd = fd};
  long result = allowed ? syscall(__NR_landlock_add_rule, ruleset, LANDLOCK_RULE_PATH, &rule, 0) : 0;
  int code = errno;
  close(fd);
  errno = code;
  return result < 0 ? -1 : 0;
}

// Landlock: the system's files to read, the folder to read and write, the tool to execute, and on ABI 4 and later TCP only to
// the one port. 0 when it applies or the kernel has none, -1 with why when it has one that refused.
static int landlock(const struct limits *limits, struct outcome *outcome, char *why, size_t size) {
  long abi = syscall(__NR_landlock_create_ruleset, NULL, 0, LANDLOCK_VERSION_QUERY);
  if (abi < 1) return 0;
  struct landlock_attributes attributes = {0};
  attributes.handled_access_fs = abi >= 5 ? (1ULL << 16) - 1 : abi >= 3 ? (1ULL << 15) - 1 : abi == 2 ? (1ULL << 14) - 1 : (1ULL << 13) - 1;
  size_t length = sizeof attributes.handled_access_fs;
  if (abi >= 4) {
    attributes.handled_access_net = NET_BIND_TCP | NET_CONNECT_TCP;
    length += sizeof attributes.handled_access_net;
  }
  if (abi >= 6) {
    attributes.scoped = SCOPE_ABSTRACT_UNIX_SOCKET | SCOPE_SIGNAL;
    length += sizeof attributes.scoped;
  }
  int ruleset = (int)syscall(__NR_landlock_create_ruleset, &attributes, length, 0);
  if (ruleset < 0) return refuse(why, size, "Landlock refused the rules (%s).", strerror(errno));
  uint64_t handled = attributes.handled_access_fs, reading = FS_READ_FILE | FS_READ_DIR;
  // No links: one that it left in the folder, to a key or a library, would be followed by the engine that uploads or serves the file.
  uint64_t writing = reading | FS_WRITE_FILE | FS_REMOVE_FILE | FS_REMOVE_DIR | FS_MAKE_REG | FS_MAKE_DIR | FS_REFER | FS_TRUNCATE;
  int problem = 0;
  for (const char *const *path = system_files; *path && !problem; path++) problem = allow(ruleset, *path, reading, handled);
  if (!problem) problem = allow(ruleset, "/dev/null", FS_READ_FILE | FS_WRITE_FILE | FS_TRUNCATE, handled);
  if (!problem && limits->folder) problem = allow(ruleset, limits->folder, writing, handled);
  if (!problem && limits->script) problem = allow(ruleset, limits->script, FS_READ_FILE, handled);
  if (!problem && limits->tool) problem = allow(ruleset, limits->tool, FS_READ_FILE | FS_EXECUTE, handled);
  if (!problem && limits->loader) problem = allow(ruleset, limits->loader, FS_READ_FILE | FS_EXECUTE, handled);
  for (size_t index = 0; index < sizeof limits->folders / sizeof *limits->folders && !problem; index++) {
    if (limits->folders[index]) problem = allow(ruleset, limits->folders[index], writing, handled);
  }
  for (size_t index = 0; index < sizeof limits->programs / sizeof *limits->programs && !problem; index++) {
    if (limits->programs[index]) problem = allow(ruleset, limits->programs[index], FS_READ_FILE | FS_EXECUTE, handled);
  }
  if (!problem && abi >= 4 && limits->network != SWIRL_GUARD_NO_NETWORK) {
    struct landlock_port_rule rule = {.allowed_access = NET_CONNECT_TCP, .port = (uint64_t)limits->port};
    problem = syscall(__NR_landlock_add_rule, ruleset, LANDLOCK_RULE_PORT, &rule, 0) < 0 ? -1 : 0;
  }
  if (!problem) problem = syscall(__NR_landlock_restrict_self, ruleset, 0) < 0 ? -1 : 0;
  int code = errno;
  close(ruleset);
  if (problem) return refuse(why, size, "Landlock refused a rule (%s).", strerror(code));
  outcome->landlock = (int)abi;
  return 0;
}

// A seccomp program, made one instruction at a time. Each test of a call jumps over what follows unless it's that call.
struct program {
  struct sock_filter code[256];
  unsigned count;
  int isFull;
};

static void emit(struct program *program, struct sock_filter instruction) {
  if (program->count == sizeof program->code / sizeof *program->code) {
    program->isFull = 1;
    return;
  }
  program->code[program->count++] = instruction;
}

#define STATEMENT(code, value) ((struct sock_filter)BPF_STMT((code), (value)))
#define JUMP(code, value, yes, no) ((struct sock_filter)BPF_JUMP((code), (value), (yes), (no)))
#define LOAD_ARGUMENT(n) STATEMENT(BPF_LD | BPF_W | BPF_ABS, (unsigned)(offsetof(struct seccomp_data, args) + 8 * (n)))
#define ANSWER(value) STATEMENT(BPF_RET | BPF_K, (value))
#define REFUSAL(code) ANSWER(SECCOMP_RET_ERRNO | ((unsigned)(code) & SECCOMP_RET_DATA))

static unsigned when(struct program *program, unsigned number) {
  emit(program, JUMP(BPF_JMP | BPF_JEQ | BPF_K, number, 0, 0));
  return program->count - 1;
}

static void otherwise(struct program *program, unsigned at) {
  if (!program->isFull) program->code[at].jf = (unsigned char)(program->count - at - 1);
}

static void refuse_call(struct program *program, unsigned number, int code) {
  unsigned at = when(program, number);
  emit(program, REFUSAL(code));
  otherwise(program, at);
}

// Signals only to itself: the first argument is its own process.
static void only_self(struct program *program, unsigned number, unsigned self) {
  unsigned at = when(program, number);
  emit(program, LOAD_ARGUMENT(0));
  emit(program, JUMP(BPF_JMP | BPF_JEQ | BPF_K, self, 0, 1));
  emit(program, ANSWER(SECCOMP_RET_ALLOW));
  emit(program, REFUSAL(EPERM));
  otherwise(program, at);
}

// Signals to one process by its number, for yt-dlp, which ends what it started, and whose unpacking program passes them on to
// it: never to a group (0 and below), to everyone (-1), or to `parent`, Swirl's engine. The kernel reads a process number from the
// lower half of the argument, where one above 2^31 is below 0. Landlock keeps them to its own processes, from Linux 6.12.
static void by_number(struct program *program, unsigned number, unsigned parent) {
  unsigned at = when(program, number);
  emit(program, LOAD_ARGUMENT(0));
  emit(program, JUMP(BPF_JMP | BPF_JEQ | BPF_K, 0, 3, 0));
  emit(program, JUMP(BPF_JMP | BPF_JGE | BPF_K, 0x80000000U, 2, 0));
  emit(program, JUMP(BPF_JMP | BPF_JEQ | BPF_K, parent, 1, 0));
  emit(program, ANSWER(SECCOMP_RET_ALLOW));
  emit(program, REFUSAL(EPERM));
  otherwise(program, at);
}

// Arguments are 64 bits, and the numbers looked at are in the lower half, which comes first on both processors.
_Static_assert(__BYTE_ORDER__ == __ORDER_LITTLE_ENDIAN__, "The filter reads the lower half of each argument first.");

static int seccomp_filter(int network, int signals_children, struct outcome *outcome, char *why, size_t size) {
  struct program program = {.count = 0, .isFull = 0};
  emit(&program, STATEMENT(BPF_LD | BPF_W | BPF_ABS, (unsigned)offsetof(struct seccomp_data, arch)));
  emit(&program, JUMP(BPF_JMP | BPF_JEQ | BPF_K, NATIVE_ARCHITECTURE, 1, 0));
  emit(&program, ANSWER(SECCOMP_RET_KILL_PROCESS));
  emit(&program, STATEMENT(BPF_LD | BPF_W | BPF_ABS, (unsigned)offsetof(struct seccomp_data, nr)));
#ifdef __x86_64__
  // x32's calls come with this architecture and a bit of their own.
  emit(&program, JUMP(BPF_JMP | BPF_JGE | BPF_K, 0x40000000U, 0, 1));
  emit(&program, ANSWER(SECCOMP_RET_KILL_PROCESS));
#endif
  if (network == SWIRL_GUARD_NO_NETWORK) {
    refuse_call(&program, __NR_socket, EACCES);
  } else {
    // TCP over IPv4 or IPv6, and nothing else: no UDP, raw, packet, netlink or Unix sockets.
    unsigned at = when(&program, __NR_socket);
    emit(&program, LOAD_ARGUMENT(0));
    emit(&program, JUMP(BPF_JMP | BPF_JEQ | BPF_K, AF_INET, 1, 0));
    emit(&program, JUMP(BPF_JMP | BPF_JEQ | BPF_K, AF_INET6, 0, 7));
    emit(&program, LOAD_ARGUMENT(1));
    emit(&program, STATEMENT(BPF_ALU | BPF_AND | BPF_K, 0xf));
    emit(&program, JUMP(BPF_JMP | BPF_JEQ | BPF_K, SOCK_STREAM, 0, 4));
    emit(&program, LOAD_ARGUMENT(2));
    emit(&program, JUMP(BPF_JMP | BPF_JEQ | BPF_K, 0, 1, 0));
    emit(&program, JUMP(BPF_JMP | BPF_JEQ | BPF_K, IPPROTO_TCP, 0, 1));
    emit(&program, ANSWER(SECCOMP_RET_ALLOW));
    emit(&program, REFUSAL(EACCES));
    otherwise(&program, at);
  }
  // A pair of connected sockets reaches nothing else.
  unsigned pair = when(&program, __NR_socketpair);
  emit(&program, LOAD_ARGUMENT(0));
  emit(&program, JUMP(BPF_JMP | BPF_JEQ | BPF_K, AF_UNIX, 0, 1));
  emit(&program, ANSWER(SECCOMP_RET_ALLOW));
  emit(&program, REFUSAL(EACCES));
  otherwise(&program, pair);
  // Nothing listens, on any kernel: Landlock only says so for TCP, from ABI 4.
  refuse_call(&program, __NR_listen, EACCES);
  // io_uring makes sockets and connections without these calls.
  refuse_call(&program, __NR_io_uring_setup, ENOSYS);
  refuse_call(&program, __NR_io_uring_enter, ENOSYS);
  refuse_call(&program, __NR_io_uring_register, ENOSYS);
  // No namespaces of its own. clone3's flags can't be read here, so it's said to be missing and the C library uses clone.
  refuse_call(&program, __NR_clone3, ENOSYS);
  refuse_call(&program, __NR_unshare, EPERM);
  refuse_call(&program, __NR_setns, EPERM);
  unsigned clone = when(&program, __NR_clone);
  emit(&program, LOAD_ARGUMENT(0));
  emit(&program,
       JUMP(BPF_JMP | BPF_JSET | BPF_K, CLONE_NEWNS | CLONE_NEWCGROUP | CLONE_NEWUTS | CLONE_NEWIPC | CLONE_NEWUSER | CLONE_NEWPID | CLONE_NEWNET, 1, 0));
  emit(&program, ANSWER(SECCOMP_RET_ALLOW));
  emit(&program, REFUSAL(EPERM));
  otherwise(&program, clone);
  // Nothing of other processes of the same user, such as Swirl's engine.
  refuse_call(&program, __NR_ptrace, EPERM);
  refuse_call(&program, __NR_process_vm_readv, EPERM);
  refuse_call(&program, __NR_process_vm_writev, EPERM);
  refuse_call(&program, __NR_pidfd_open, EPERM);
  refuse_call(&program, __NR_pidfd_getfd, EPERM);
  refuse_call(&program, __NR_pidfd_send_signal, EPERM);
  refuse_call(&program, __NR_tkill, EPERM);
  unsigned self = (unsigned)getpid(), parent = (unsigned)getppid();
  void (*rule)(struct program *, unsigned, unsigned) = signals_children ? by_number : only_self;
  unsigned allowed = signals_children ? parent : self;
  rule(&program, __NR_kill, allowed);
  rule(&program, __NR_tgkill, allowed);
  rule(&program, __NR_rt_sigqueueinfo, allowed);
  rule(&program, __NR_rt_tgsigqueueinfo, allowed);
  // Parts of the kernel a tool never needs, which give a way in more often than others.
  refuse_call(&program, __NR_bpf, EPERM);
  refuse_call(&program, __NR_perf_event_open, EPERM);
  refuse_call(&program, __NR_userfaultfd, EPERM);
  refuse_call(&program, __NR_keyctl, EPERM);
  refuse_call(&program, __NR_add_key, EPERM);
  refuse_call(&program, __NR_request_key, EPERM);
  emit(&program, ANSWER(SECCOMP_RET_ALLOW));
  if (program.isFull) return refuse(why, size, "The seccomp filter doesn't fit.");
  struct sock_fprog filter = {.len = (unsigned short)program.count, .filter = program.code};
  if (prctl(PR_SET_SECCOMP, SECCOMP_MODE_FILTER, &filter, 0, 0)) {
    int code = errno;
    // A kernel without filters, or a service that forbids them, is reported. One that takes a filter that allows everything but
    // not this one would have the tool run without it: that's a mistake here, and nothing runs.
    struct sock_filter everything = ANSWER(SECCOMP_RET_ALLOW);
    struct sock_fprog trial = {.len = 1, .filter = &everything};
    if ((code == EINVAL || code == ENOSYS || code == EPERM || code == EACCES) && prctl(PR_SET_SECCOMP, SECCOMP_MODE_FILTER, &trial, 0, 0)) return 0;
    return refuse(why, size, "The seccomp filter was refused (%s).", strerror(code));
  }
  outcome->seccomp = 1;
  return 0;
}

// How many tasks this user has now, as RLIMIT_NPROC counts them: every thread of every process whose real user it is. -1
// without /proc.
static long user_tasks(void) {
  DIR *processes = opendir("/proc");
  if (!processes) return -1;
  unsigned user = (unsigned)getuid();
  long count = 0;
  struct dirent *entry;
  while ((entry = readdir(processes))) {
    if (entry->d_name[0] < '1' || entry->d_name[0] > '9' || strlen(entry->d_name) > 10) continue;
    char path[32], line[256];
    snprintf(path, sizeof path, "/proc/%.10s/status", entry->d_name);
    FILE *file = fopen(path, "re");
    if (!file) continue;
    unsigned real = 0;
    long threads = 1;
    int isKnown = 0;
    while (fgets(line, sizeof line, file)) {
      if (sscanf(line, "Uid: %u", &real) == 1) isKnown = 1;
      if (!strncmp(line, "Threads:", 8)) threads = strtol(line + 8, NULL, 10);
    }
    fclose(file);
    if (isKnown && real == user) count += threads > 0 ? threads : 1;
  }
  closedir(processes);
  return count;
}

// Everything, in the order it has to happen: limits, no new privileges, a namespace while it's still allowed, Landlock while
// /proc/self can be written, and the filter last, since it forbids namespaces.
static int confine(const struct limits *limits, struct outcome *outcome, char *why, size_t size) {
  memset(outcome, 0, sizeof *outcome);
  long pages = sysconf(_SC_PHYS_PAGES), page = sysconf(_SC_PAGESIZE);
  rlim_t memory = pages > 0 && page > 0 ? (rlim_t)pages * (rlim_t)page * 2 : 0;
  // Room for its threads and the C library's reserves, and no more than twice the memory there is.
  if (memory < (8ULL << 30)) memory = 8ULL << 30;
  lower(RLIMIT_AS, memory);
  lower(RLIMIT_CORE, 0);
  lower(RLIMIT_NOFILE, 1024);
  lower(RLIMIT_MEMLOCK, 64 << 10);
  lower(RLIMIT_MSGQUEUE, 0);
  lower(RLIMIT_RTPRIO, 0);
  // yt-dlp's processor time, which each tool it starts has too, and room for the processes and threads of one run besides
  // what this user runs already, the way the kernel counts them.
  if (limits->seconds) lower(RLIMIT_CPU, limits->seconds);
  long tasks = limits->processes ? user_tasks() : -1;
  if (tasks >= 0) lower(RLIMIT_NPROC, (rlim_t)(tasks + limits->processes));
  if (prctl(PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0)) return refuse(why, size, "It can't give up privileges (%s).", strerror(errno));
  if (limits->network == SWIRL_GUARD_NO_NETWORK) {
    uid_t user = getuid();
    gid_t group = getgid();
    if (!unshare(CLONE_NEWUSER | CLONE_NEWNET)) {
      // Itself as itself. Root stays unmapped, so that it has no rights over others' files in there.
      if (user != 0) {
        char map[64];
        write_file("/proc/self/setgroups", "deny");
        snprintf(map, sizeof map, "%u %u 1\n", (unsigned)user, (unsigned)user);
        write_file("/proc/self/uid_map", map);
        snprintf(map, sizeof map, "%u %u 1\n", (unsigned)group, (unsigned)group);
        write_file("/proc/self/gid_map", map);
      }
      outcome->network_namespace = 1;
    } else {
      outcome->namespace_error = errno;
    }
  }
  if (landlock(limits, outcome, why, size)) return -1;
  return seccomp_filter(limits->network, limits->signals_children, outcome, why, size);
}

static void report(const struct outcome *outcome) {
  char landlock[96];
  if (outcome->landlock >= 4) {
    snprintf(landlock, sizeof landlock, "Landlock %d (files, and TCP only to the one port a run needs)", outcome->landlock);
  } else if (outcome->landlock) {
    snprintf(landlock, sizeof landlock, "Landlock %d (files; TCP ports need Linux 6.7)", outcome->landlock);
  } else {
    snprintf(landlock, sizeof landlock, "no Landlock (the kernel has none, or it's off)");
  }
  const char *filter = outcome->seccomp ? "a seccomp filter (no UDP, raw, packet, netlink or Unix sockets)" : "no seccomp filter (the system doesn't allow one)";
  const char *space = outcome->network_namespace ? "a network namespace for runs without network"
                      : outcome->namespace_error == EPERM ? "no network namespace (namespaces aren't allowed here)"
                                                          : "no network namespace (unprivileged user namespaces are off)";
  printf("no new privileges, %s, %s, %s, resource limits\n", landlock, filter, space);
}

// The program that loads a tool, from its ELF header: what has to be executable besides the tool. 1 when there's none.
static int loader_of(const char *path, char *loader, size_t size) {
  int fd = open(path, O_RDONLY | O_CLOEXEC);
  if (fd < 0) return -1;
  Elf64_Ehdr header;
  int found = 1;
  if (pread(fd, &header, sizeof header, 0) == (ssize_t)sizeof header && !memcmp(header.e_ident, ELFMAG, SELFMAG) &&
      header.e_ident[EI_CLASS] == ELFCLASS64 && (size_t)header.e_phentsize == sizeof(Elf64_Phdr) && header.e_phnum < 512) {
    for (unsigned index = 0; index < (unsigned)header.e_phnum && found == 1; index++) {
      Elf64_Phdr entry;
      off_t at = (off_t)(header.e_phoff + (Elf64_Off)index * sizeof entry);
      if (pread(fd, &entry, sizeof entry, at) != (ssize_t)sizeof entry) break;
      if (entry.p_type != PT_INTERP) continue;
      found = -1;
      if (entry.p_filesz < 2 || entry.p_filesz >= size) break;
      if (pread(fd, loader, entry.p_filesz, (off_t)entry.p_offset) != (ssize_t)entry.p_filesz) break;
      loader[entry.p_filesz] = 0;
      found = 0;
    }
  } else {
    found = -1;
  }
  close(fd);
  return found;
}

// The real tool as a full path without links, and the program that loads it. 0, or -1.
static int real_tool(const char *path, char *tool, char *loader, size_t size) {
  char *full = access(path, X_OK) ? NULL : realpath(path, NULL);
  if (!full || strlen(full) >= size) {
    free(full);
    return -1;
  }
  memcpy(tool, full, strlen(full) + 1);
  free(full);
  int found = loader_of(tool, loader, size);
  if (found == 1) loader[0] = 0;
  return found < 0 ? -1 : 0;
}

// yt-dlp, which reads sites and runs the tools above: its own build, which unpacks itself into its own folder and starts itself
// again from there. It may read the system's files, read and run itself and the tools it starts (Swirl's guard as ffmpeg and
// qjs, QuickJS and the system's FFmpeg, which the guard confines further), read and write its own folder, the download's and
// the cache, and read one lookup; over TCP it reaches only the relay; and it has its own processor time and processes.
static int start_ytdlp(int argc, char **argv, const char *tools) {
  static char storage[6 * PATH_MAX], texts[3 * PATH_MAX + 64], why[512], found[7][PATH_MAX], loaders[7][PATH_MAX];
  if (argc < 2) return fail("It has no program to start.");
  if (argc > 4096) return fail("It has too many arguments.");
  swirl_guard_ytdlp_policy policy;
  if (swirl_guard_ytdlp_policy_from(getenv("http_proxy"), argv[1], getenv("SWIRL_SCRATCH"), getenv("SWIRL_FOLDER"), getenv("SWIRL_CACHE"),
                                    getenv("SWIRL_READ"), getenv("SWIRL_TIME"), &policy, storage, sizeof storage, why, sizeof why)) {
    return fail(why);
  }
  extern char **environ;
  const char *environment[64];
  if (swirl_guard_ytdlp_environment((const char *const *)environ, &policy, environment, 64, texts, sizeof texts) < 0) return fail("Its environment is too large.");
  struct limits limits = {.network = SWIRL_GUARD_RELAY, .port = policy.relay_port, .folder = policy.scratch, .script = policy.input};
  limits.folders[0] = policy.folder;
  limits.folders[1] = policy.cache;
  limits.signals_children = 1;
  limits.seconds = (rlim_t)policy.seconds;
  limits.processes = 512;
  // Itself first. Then the guard and the real tools wherever they are: a program it can't run is one it doesn't need.
  const char *names[7] = {policy.program, "ffmpeg", "js/qjs", "quickjs", "system/ffmpeg", "/usr/bin/ffmpeg", "/usr/local/bin/ffmpeg"};
  int count = 0;
  for (int index = 0; index < 7; index++) {
    char path[2 * PATH_MAX];
    snprintf(path, sizeof path, "%s%s%s", names[index][0] == '/' ? "" : tools, names[index][0] == '/' ? "" : "/", names[index]);
    if (real_tool(path, found[index], loaders[index], PATH_MAX)) {
      if (index == 0) return fail("yt-dlp isn't among Swirl's tools.");
      continue;
    }
    if (index == 0) {
      limits.tool = found[0];
      limits.loader = loaders[0][0] ? loaders[0] : NULL;
      continue;
    }
    limits.programs[count++] = found[index];
    if (loaders[index][0]) limits.programs[count++] = loaders[index];
  }
  struct outcome outcome;
  if (confine(&limits, &outcome, why, sizeof why)) return fail(why);
  // Its first argument is the program, which yt-dlp sees as its own name.
  execve(policy.program, argv + 1, (char *const *)environment);
  return fail(strerror(errno));
}

int main(int argc, char **argv) {
  char self[PATH_MAX], tools[PATH_MAX], tool[PATH_MAX], loader[PATH_MAX], why[512];
  ssize_t length = readlink("/proc/self/exe", self, sizeof self - 1);
  if (length <= 0) return fail("Swirl's guard can't find itself.");
  self[length] = 0;
  const char *name = strrchr(self, '/') + 1;
  int isScript = !strcmp(name, "qjs"), isDownloader = !strcmp(name, "ytdlp");
  if (isScript) tool_name = "qjs";
  if (isDownloader) tool_name = "yt-dlp";
  if (!isScript && !isDownloader && strcmp(name, "ffmpeg")) return fail("Swirl's guard only stands in for ffmpeg, qjs and yt-dlp.");
  // tools/ffmpeg, tools/ytdlp, and tools/js/qjs.
  memcpy(tools, self, (size_t)length + 1);
  *strrchr(tools, '/') = 0;
  if (isScript) {
    char *slash = strrchr(tools, '/');
    if (!slash || slash == tools) return fail("Swirl's guard isn't among the tools.");
    *slash = 0;
  }
  struct limits limits = {.network = SWIRL_GUARD_NO_NETWORK};
  struct outcome outcome;
  // What this system allows, said by the same program that applies it: for the server's log and `swirl-server check`.
  if (argc == 2 && !strcmp(argv[1], "--swirl-isolation")) {
    if (confine(&limits, &outcome, why, sizeof why)) return fail(why);
    report(&outcome);
    return 0;
  }
  if (isDownloader) return start_ytdlp(argc, argv, tools);
  const char *language = getenv("LANG");
  char home[PATH_MAX + 8], temporary[PATH_MAX + 8], proxy[1024], lang[64], script[PATH_MAX], folder[PATH_MAX];
  snprintf(lang, sizeof lang, "LANG=%s", language && strlen(language) < 40 ? language : "C.UTF-8");
  const char *environment[8] = {"PATH=/usr/bin:/bin", lang};
  int variables = 2;
  const char **arguments = (const char **)argv;
  // The policy points into `folder`, which `limits` keeps until the end.
  swirl_guard_policy policy;
  if (isScript) {
    snprintf(tool, sizeof tool, "%s/quickjs", tools);
    if (real_tool(tool, tool, loader, sizeof tool)) return fail("QuickJS isn't among Swirl's tools.");
    // The script it runs, which yt-dlp names last: the one file it may read.
    char *real = argc > 1 ? realpath(argv[argc - 1], NULL) : NULL;
    struct stat status;
    if (real && strlen(real) < sizeof script && !stat(real, &status) && S_ISREG(status.st_mode)) {
      memcpy(script, real, strlen(real) + 1);
      limits.script = script;
    }
    free(real);
  } else {
    if (swirl_guard_policy_from(getenv("http_proxy"), getenv("SWIRL_ADDRESS"), getenv("SWIRL_FOLDER"), &policy, folder, sizeof folder, why,
                                sizeof why)) {
      return fail(why);
    }
    if (argc > 4096) return fail("It has too many arguments.");
    int capacity = argc * 7 + 8, network;
    arguments = calloc((size_t)capacity + 1, sizeof *arguments);
    if (!arguments) return fail("There's no memory for its arguments.");
    int count = swirl_guard_ffmpeg_arguments(argc, (const char *const *)argv, &policy, arguments, capacity, &network, why, sizeof why);
    if (count < 0) return fail(why);
    arguments[count] = NULL;
    // The system's FFmpeg, which package.sh links among the tools.
    const char *candidates[] = {NULL, "/usr/bin/ffmpeg", "/usr/local/bin/ffmpeg"};
    char linked[PATH_MAX + 16];
    snprintf(linked, sizeof linked, "%s/system/ffmpeg", tools);
    candidates[0] = linked;
    int isFound = 0;
    for (size_t index = 0; index < sizeof candidates / sizeof *candidates && !isFound; index++) {
      // Never the guard itself, which would start itself again and again.
      isFound = !real_tool(candidates[index], tool, loader, sizeof tool) && strcmp(tool, self);
    }
    if (!isFound) return fail("FFmpeg isn't there: install the system's (apt install ffmpeg).");
    limits.network = network;
    limits.port = network == SWIRL_GUARD_RELAY ? policy.relay_port : network == SWIRL_GUARD_LOCAL ? policy.local_port : 0;
    limits.folder = policy.folder;
    if (policy.folder) {
      snprintf(home, sizeof home, "HOME=%s", policy.folder);
      snprintf(temporary, sizeof temporary, "TMPDIR=%s", policy.folder);
      environment[variables++] = home;
      environment[variables++] = temporary;
    } else {
      environment[variables++] = "HOME=/";
    }
    // Only a run that reads from the web knows the way out, and nothing on its list of exceptions, which FFmpeg would apply
    // to any name that ends in one, such as x.localhost.
    if (network == SWIRL_GUARD_RELAY) {
      if (snprintf(proxy, sizeof proxy, "http_proxy=%s", policy.proxy) >= (int)sizeof proxy) return fail("Its proxy is too long.");
      environment[variables++] = proxy;
    }
  }
  const char *zone = getenv("TZ");
  char zone_text[96];
  if (zone && strlen(zone) < 64) {
    snprintf(zone_text, sizeof zone_text, "TZ=%s", zone);
    environment[variables++] = zone_text;
  }
  environment[variables] = NULL;
  limits.tool = tool;
  limits.loader = loader[0] ? loader : NULL;
  if (confine(&limits, &outcome, why, sizeof why)) return fail(why);
  execve(tool, (char *const *)arguments, (char *const *)environment);
  return fail(strerror(errno));
}
#endif
