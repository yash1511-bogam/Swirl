#ifndef SWIRL_TOOL_GUARD_H
#define SWIRL_TOOL_GUARD_H
// Swirl Server's guard for FFmpeg, QuickJS and yt-dlp (ToolGuard.c): what FFmpeg's command line may do, and what one run of
// yt-dlp may reach, decided before they start. Server/package.sh builds the same file as the program that stands in for the
// tools, which adds the kernel's limits.
#include <stddef.h>

#pragma clang assume_nonnull begin

// Where one run of FFmpeg may go, from what Swirl put into its environment.
typedef struct {
  // Swirl's relay on 127.0.0.1, as yt-dlp hands it on in http_proxy: every input from the web goes there. NULL without.
  const char *_Nullable proxy;
  int relay_port;
  // The one port on this device it may read from (SWIRL_ADDRESS, "localhost:<port>"), 0 without.
  int local_port;
  // The only folder it may read and write besides the system's, as a full path without links, or NULL.
  const char *_Nullable folder;
} swirl_guard_policy;

// What one run needs, as swirl_guard_ffmpeg_arguments found it.
enum {
  SWIRL_GUARD_NO_NETWORK = 0,
  SWIRL_GUARD_RELAY = 1,
  SWIRL_GUARD_LOCAL = 2,
};

// The policy from FFmpeg's environment: http_proxy, SWIRL_ADDRESS and SWIRL_FOLDER, each NULL when it isn't set. The folder's
// full path goes into `folder_buffer`. 0, or -1 with why in `why`.
int swirl_guard_policy_from(const char *_Nullable http_proxy, const char *_Nullable address, const char *_Nullable folder,
                            swirl_guard_policy *policy, char *folder_buffer, size_t folder_size, char *why, size_t why_size);

// FFmpeg's arguments as they may run, the program's name first: `arguments` with options of Swirl's own before each input,
// into `result`, which has room for `capacity`. The count, or -1 with why in `why`. `network` says what the run needs:
// SWIRL_GUARD_NO_NETWORK, SWIRL_GUARD_RELAY or SWIRL_GUARD_LOCAL. Paths that aren't full are taken from the current folder.
int swirl_guard_ffmpeg_arguments(int count, const char *const _Nonnull *_Nonnull arguments, const swirl_guard_policy *policy,
                                 const char *_Nullable *_Nonnull result, int capacity, int *network, char *why, size_t why_size);

// Whether an http or https address is this device by FFmpeg's reading of it: the name localhost, or a loopback address by its
// number. 1 or 0.
int swirl_guard_is_this_device(const char *url);

// The most processor time one run of yt-dlp may have, in seconds, and each FFmpeg it starts with it: a day.
#define SWIRL_GUARD_YTDLP_SECONDS 86400

// What one run of yt-dlp may reach, from what Swirl put into its environment (ToolGuard.c, as tools/ytdlp). Paths are full and
// without links, in the storage the policy was made in.
typedef struct {
  // Swirl's relay on 127.0.0.1 (http_proxy): yt-dlp's only way out, and its only TCP port.
  const char *_Nullable proxy;
  int relay_port;
  // yt-dlp's own build, the bundled one or a newer one that was checked, to read and run, and nothing to write.
  const char *_Nullable program;
  // A folder of this run's own (SWIRL_SCRATCH): its home, and where it unpacks itself. It reads and writes there.
  const char *_Nullable scratch;
  // The download's folder (SWIRL_FOLDER) and yt-dlp's cache (SWIRL_CACHE), to read and write, or NULL.
  const char *_Nullable folder;
  const char *_Nullable cache;
  // One more file it may read (SWIRL_READ): a lookup it saved before. NULL without.
  const char *_Nullable input;
  // Processor time (SWIRL_TIME), at most SWIRL_GUARD_YTDLP_SECONDS.
  long seconds;
} swirl_guard_ytdlp_policy;

// The policy for yt-dlp from its environment and the program it's to start, each NULL when it isn't there. The paths go into
// `storage`. 0, or -1 with why in `why`.
int swirl_guard_ytdlp_policy_from(const char *_Nullable http_proxy, const char *_Nullable program, const char *_Nullable scratch,
                                  const char *_Nullable folder, const char *_Nullable cache, const char *_Nullable input,
                                  const char *_Nullable seconds, swirl_guard_ytdlp_policy *policy, char *storage, size_t storage_size,
                                  char *why, size_t why_size);

// yt-dlp's environment from the one the guard was started with, which ends with NULL: PATH, HOME and TMPDIR of its own, and
// only the variables it and its tools need, into `result`, which has room for `capacity` and ends with NULL. Texts that are made
// go into `storage`. The count, or -1 when there isn't room.
int swirl_guard_ytdlp_environment(const char *_Nullable const *_Nullable environment, const swirl_guard_ytdlp_policy *policy,
                                  const char *_Nullable *_Nonnull result, int capacity, char *storage, size_t storage_size);

#pragma clang assume_nonnull end

#endif
