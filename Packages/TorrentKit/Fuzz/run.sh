#!/bin/bash
# Builds and runs the automatic attack tests (fuzzing). Nothing reaches the public network: servers, peers and sessions are
# played on this Mac, on its loopback interface or in memory.
#
# Usage: Packages/TorrentKit/Fuzz/run.sh <command> [arguments]
#   list                          the targets: name, area, kind, longest input
#   check [runs]                  every target's seeds and regressions once, then each parser with that many changed inputs
#                                 from a fixed seed, and every folder belonging to a target (default 2000; what pull
#                                 requests get, the same on every machine)
#   fuzz <target> [seconds]       the built-in driver, with Address- and UndefinedBehaviorSanitizer and coverage feedback (default 300 s)
#   area <area> [seconds]         `fuzz` for each target of an area, such as TorrentEngine (default 300 s each)
#   libfuzzer <target> [seconds] [flags…]
#                                 the same with libFuzzer, which needs a swift.org toolchain: Xcode's has no libFuzzer. Choose
#                                 one with TOOLCHAINS (for example TOOLCHAINS=swift), or give its swift with SWIFT.
#   coverage <target>             replays the target's inputs in a build that counts lines, and writes llvm-cov's reports
#   replay <target> <file>…       runs saved inputs once, such as a crash-… file, in the driver's build
#   keep <folder>                 copies what broke something, from …/findings, into <folder>/<target>/ as Regressions has its
#                                 files, leaving out what Regressions or <folder> have already
#
# Inputs that reach new code collect in $SWIRL_FUZZ_WORK/corpus/<target>, findings in …/findings/<target>, and a line per
# run in …/stats.jsonl (default work folder: build/fuzz in the repository). FTP goes through ccurl.c and macOS's libcurl, the
# same calls as on phones; libcurl itself is fuzzed by OSS-Fuzz. Swirl Server's own entrances are a package of their own with
# the same commands: Server/ServerFuzz/run.sh, which sets SWIRL_FUZZ_PACKAGE and SWIRL_FUZZ_PRODUCT for this script.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd -P)
root=$(cd "$here/../../.." && pwd -P)
# The package to build, which also has the Dictionaries and Regressions of its targets, and its program.
package=${SWIRL_FUZZ_PACKAGE:-$here}
product=${SWIRL_FUZZ_PRODUCT:-swirl-fuzz}
work=${SWIRL_FUZZ_WORK:-$root/build/fuzz}
swift=${SWIFT:-swift}
# Local Peer Discovery's target joins its multicast group, which the network's routers hear about: only here, not in tests.
export SWIRL_FUZZ_MULTICAST=1
# Undefined behaviour, which the C parts can have, ends the run like a crash, so that the input is kept.
export UBSAN_OPTIONS=${UBSAN_OPTIONS:-halt_on_error=1:print_stacktrace=1}
mkdir -p "$work"

# One build for each way of running, so that switching doesn't build everything again.
build() {
  local kind=$1 scratch="$work/build-$product-$1"
  local flags=(--package-path "$package" --scratch-path "$scratch" --product "$product" -Xswiftc -enable-testing)
  case "$kind" in
    check) flags+=(-c debug --sanitize=address --sanitize=undefined) ;;
    driver) flags+=(-c release --sanitize=address --sanitize=undefined -Xswiftc -sanitize-coverage=edge,inline-8bit-counters -Xswiftc -DSWIRL_SANCOV) ;;
    libfuzzer) flags+=(-c release --sanitize=fuzzer --sanitize=address --sanitize=undefined -Xswiftc -DSWIRL_LIBFUZZER -Xswiftc -parse-as-library) ;;
    coverage) flags+=(-c debug --enable-code-coverage) ;;
  esac
  "$swift" build "${flags[@]}" >&2 || return 1
  echo "$("$swift" build "${flags[@]}" --show-bin-path)/$product"
}

# A target's dictionary, if it has one, and its regressions, if there are any: into `extra`. Bash 3.2, which macOS has,
# calls an empty array unbound, so it's expanded as ${extra[@]+"${extra[@]}"}.
extras() {
  extra=()
  if [ -e "$package/Dictionaries/$1.dict" ]; then extra+=("-dict=$package/Dictionaries/$1.dict"); fi
  if [ -d "$package/Regressions/$1" ]; then extra+=("$package/Regressions/$1"); fi
  return 0
}

# Runs one target with the driver's build. Its status is the driver's: 1 for a finding.
fuzz() {
  local program=$1 target=$2 seconds=$3
  local corpus="$work/corpus/$target" findings="$work/findings/$target/"
  mkdir -p "$corpus" "$findings"
  extras "$target"
  local status=0
  "$program" --target="$target" -max_total_time="$seconds" -seed=0 -artifact_prefix="$findings" --stats="$work/stats.jsonl" \
    "$corpus" ${extra[@]+"${extra[@]}"} < /dev/null || status=$?
  # A run that found something ends at once, without its line: `--summarize` counts this one.
  if [ "$status" -ne 0 ]; then printf '{"target":"%s","finding":true,"status":%d}\n' "$target" "$status" >> "$work/stats.jsonl"; fi
  return "$status"
}

command=${1:-}
[ $# -gt 0 ] && shift
case "$command" in
  list)
    "$(build check)" --list
    ;;
  check)
    runs=${1:-2000}
    program=$(build check)
    "$program" --check="$package"
    mkdir -p "$work/findings"
    failed=()
    while IFS=$'\t' read -r target _ kind _; do
      extras "$target"
      # Exchanges take seconds for each input, so only parsers are changed here; the night changes them all. New inputs go
      # to the first folder, which isn't the repository's.
      if [ "$kind" = parser ]; then time="-runs=$runs"; else time="-runs=0"; fi
      mkdir -p "$work/check/$target"
      if ! "$program" --target="$target" "$time" -seed=1 -artifact_prefix="$work/findings/$target-" "$work/check/$target" ${extra[@]+"${extra[@]}"} \
        < /dev/null; then
        failed+=("$target")
      fi
    done < <("$program" --list)
    if [ ${#failed[@]} -gt 0 ]; then
      echo "Broken: ${failed[*]}. The inputs that did it are in $work/findings." >&2
      exit 1
    fi
    ;;
  fuzz)
    target=${1:?Which target? See \`run.sh list\`.}
    fuzz "$(build driver)" "$target" "${2:-300}"
    ;;
  area)
    area=${1:?Which area? See the second column of \`run.sh list\`, such as TorrentEngine.}
    seconds=${2:-300}
    program=$(build driver)
    failed=()
    targets=$("$program" --list | awk -F'\t' -v area="$area" '$2 == area { print $1 }')
    [ -n "$targets" ] || { echo "No targets in $area." >&2; exit 2; }
    for target in $targets; do
      fuzz "$program" "$target" "$seconds" || failed+=("$target")
    done
    if [ ${#failed[@]} -gt 0 ]; then
      echo "Findings for: ${failed[*]}, in $work/findings." >&2
      exit 1
    fi
    ;;
  libfuzzer)
    target=${1:?Which target? See \`run.sh list\`.}
    seconds=${2:-300}
    shift $(($# > 1 ? 2 : 1))
    program=$(build libfuzzer)
    corpus="$work/corpus/$target" seeds="$work/seeds/$target" findings="$work/findings/$target/"
    mkdir -p "$corpus" "$seeds" "$findings"
    extras "$target"
    # libFuzzer only takes folders of inputs, and the seeds are made in code: they're written out first, with the regressions.
    "$program" --target="$target" --export-corpus="$seeds" ${extra[@]+"${extra[@]}"}
    dict=()
    if [ -e "$package/Dictionaries/$target.dict" ]; then dict+=("-dict=$package/Dictionaries/$target.dict"); fi
    SWIRL_FUZZ_TARGET="$target" "$program" -max_total_time="$seconds" -artifact_prefix="$findings" -timeout=180 -rss_limit_mb=4096 \
      ${dict[@]+"${dict[@]}"} "$@" "$corpus" "$seeds"
    ;;
  coverage)
    target=${1:?Which target? See \`run.sh list\`.}
    program=$(build coverage)
    report="$work/coverage/$target"
    rm -rf "$report"
    mkdir -p "$report" "$work/corpus/$target"
    extras "$target"
    LLVM_PROFILE_FILE="$report/%p.profraw" "$program" --target="$target" -runs=0 "$work/corpus/$target" ${extra[@]+"${extra[@]}"} || true
    xcrun llvm-profdata merge -sparse "$report"/*.profraw -o "$report/merged.profdata"
    # The engine's own lines, or the server's: not the tests, the fuzzer, or what was built for it.
    ignore='/(Tests|Fuzz|ServerFuzz|\.build|build)/'
    xcrun llvm-cov report "$program" -instr-profile="$report/merged.profdata" -ignore-filename-regex="$ignore" > "$report/report.txt"
    xcrun llvm-cov export "$program" -instr-profile="$report/merged.profdata" -ignore-filename-regex="$ignore" -format=lcov > "$report/lcov.info"
    xcrun llvm-cov show "$program" -instr-profile="$report/merged.profdata" -ignore-filename-regex="$ignore" -format=html \
      -output-dir="$report/html" >/dev/null
    rm -f "$report"/*.profraw
    tail -1 "$report/report.txt"
    ;;
  replay)
    target=${1:?Which target? See \`run.sh list\`.}
    shift
    "$(build driver)" --target="$target" "$@"
    ;;
  keep)
    folder=${1:?Where to? A folder laid out as Regressions is.}
    mkdir -p "$folder"
    shopt -s nullglob
    kept=0
    # The driver and libFuzzer leave findings in findings/<target>/, and `check` leaves findings/<target>-<kind>-<hash>.
    for file in "$work"/findings/*/* "$work"/findings/*-*; do
      [ -f "$file" ] || continue
      name=$(basename "$file")
      if [ "$(dirname "$file")" != "$work/findings" ]; then
        target=$(basename "$(dirname "$file")")
      else
        target=${name%%-crash-*}
        target=${target%%-timeout-*}
        target=${target%%-oom-*}
        [ "$target" != "$name" ] || continue
        name=${name#"$target"-}
      fi
      # The same input under another name is kept once, and what the tests replay already isn't kept again.
      known=0
      for old in "$package/Regressions/$target"/* "$folder/$target"/*; do
        if cmp -s "$file" "$old"; then
          known=1
          break
        fi
      done
      [ "$known" -eq 0 ] || continue
      mkdir -p "$folder/$target"
      cp "$file" "$folder/$target/$name"
      echo "Kept $target/$name: once it no longer breaks anything, it belongs in $package/Regressions/$target." >&2
      kept=$((kept + 1))
    done
    echo "$kept new inputs that broke something are in $folder." >&2
    ;;
  *)
    sed -n '5,23p' "$0" | sed 's/^# \{0,1\}//'
    exit 2
    ;;
esac
