#!/bin/bash
# Repeats every number in Docs/PERFORMANCE.md with one command: builds the measurements, runs every scenario and the small
# measurements, and writes the results. Nothing reaches the public network: every peer, tracker and destination is
# simulated on this Mac, on its loopback interface.
#
# Usage: Packages/TorrentKit/Benchmarks/run.sh [options] [scenario …]
#   --size full|quick      quick is smaller and shorter, for trying a change (default: full)
#   --compare              compares with Baselines/<machine>.json, measures again what looks worse, and exits with 1 if it
#                          still is: more than 5 % slower or 10 % more memory
#                          Without anything worse, a target of the roadmap that was missed exits with 4 (Docs/PERFORMANCE.md)
#   --record               keeps these results as the baseline of this machine, for the owner to commit
#   --others LIST          also measures qBittorrent and Transmission: qbittorrent,transmission
#   --output FOLDER        where results.json, results.md and the logs of runs that failed go (default: build/benchmarks)
#   Everything else goes to `swirl-bench run`: --repeat N, --line 1gbit,unlimited, --check-data random, --no-micro, …
#
# The machine's name is $SWIRL_BENCH_MACHINE, or its model. Content and libraries are kept in $SWIRL_BENCH_WORK
# (default ~/Library/Caches/SwirlBenchmarks), which needs up to 20 GB, or 120 GB with --check-data random.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd -P)
root=$(cd "$here/../../.." && pwd -P)

size=full
compare=false
record=false
output="$root/build/benchmarks"
passed=()
while [ $# -gt 0 ]; do
  case "$1" in
    --size) size="$2"; shift 2 ;;
    --size=*) size="${1#*=}"; shift ;;
    --compare) compare=true; shift ;;
    --record) record=true; shift ;;
    --output) output="$2"; shift 2 ;;
    --output=*) output="${1#*=}"; shift ;;
    *) passed+=("$1"); shift ;;
  esac
done

machine=${SWIRL_BENCH_MACHINE:-$(sysctl -n hw.model)}
machine=$(printf '%s' "$machine" | tr -c 'A-Za-z0-9,._-' '-')
# Only numbers of the same size can be compared, so each has a baseline of its own.
if [ "$size" = quick ]; then baseline="$here/Baselines/$machine-quick.json"; else baseline="$here/Baselines/$machine.json"; fi
commit=$(git -C "$root" rev-parse HEAD 2>/dev/null || echo unknown)
if ! git -C "$root" diff --quiet HEAD -- Packages/TorrentKit 2>/dev/null; then commit="$commit-modified"; fi

echo "Building the measurements"
# The scenarios measure the engine as the apps build it. The small measurements of its internals need it built with
# -enable-testing, which goes in a build folder of its own.
xcrun swift build -c release --package-path "$here" --product swirl-bench
bin=$(xcrun swift build -c release --package-path "$here" --show-bin-path)
internals_flags=(-c release --package-path "$here" --build-path "$here/.build/internals" -Xswiftc -enable-testing -Xswiftc -DSWIRL_INTERNALS)
xcrun swift build "${internals_flags[@]}" --product swirl-internals
internals_bin=$(xcrun swift build "${internals_flags[@]}" --show-bin-path)

mkdir -p "$output"
rm -rf "$output/logs"
micro=true
for argument in ${passed[@]+"${passed[@]}"}; do [ "$argument" = --no-micro ] && micro=false; done
includes=()
if $micro; then
  echo "Small measurements of the engine's internals"
  # If they fail, the run goes on, and the missing file is a failure among the results instead of the end of everything.
  rm -f "$output/internals.json"
  if ! "$internals_bin/swirl-internals" --output "$output/internals.json" --commit "$commit"; then
    echo "✗ The small measurements of the engine's internals didn't finish." >&2
  fi
  includes=(--include "$output/internals.json")
fi

arguments=(run --size "$size" --output "$output/results.json" --markdown "$output/results.md" --logs "$output/logs" --commit "$commit" --label "$machine")
if $compare; then arguments+=(--baseline "$baseline" --confirm); fi
status=0
"$bin/swirl-bench" "${arguments[@]}" ${includes[@]+"${includes[@]}"} ${passed[@]+"${passed[@]}"} || status=$?

if $record; then
  if [ "$status" -ne 0 ] && [ "$status" -ne 1 ] && [ "$status" -ne 4 ]; then
    echo "✗ Not recorded: some runs didn't finish (see $output/logs)." >&2
    exit "$status"
  fi
  mkdir -p "$here/Baselines"
  cp "$output/results.json" "$baseline"
  echo "✓ Baseline of $machine: ${baseline#"$root"/}. Commit it to keep it."
fi
echo "Results: $output/results.md"
exit "$status"
