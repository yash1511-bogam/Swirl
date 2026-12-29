#!/bin/bash
# Prints the version that a release has on every system: the project's own, such as 1.0.0 or 0.21.001, until that's published,
# and after that its first part and the build number, such as 0.23 or 1.30. So a release gets a version of its own by setting
# MARKETING_VERSION in both Xcode projects, and nothing has to be changed back afterwards.
#
# Usage: Scripts/version.sh <build-number>
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd -P)
version=$(sed -n 's/.*"MARKETING_VERSION": "\(.*\)".*/\1/p' "$root"/Swirl.xcodeproj/project.xcproj "$root"/iOS/Swirl.xcodeproj/project.xcproj | sort -u)
[ "$(wc -l <<< "$version")" -eq 1 ] || { echo "error: the projects have different versions:" $version >&2; exit 1; }
published=$(git -C "$root" ls-remote --tags origin "refs/tags/v$version")
if [ -n "$published" ]; then version="${version%%.*}.${1:?Usage: $0 <build-number>}"; fi
echo "$version"
