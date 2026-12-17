#!/bin/sh
# The version build settings every iOS build passes to xcodebuild: the
# repository's CHANGELOG.md version (shared with the Mac app) and the commit
# count as the build number. Prints one setting per line,
#   MARKETING_VERSION=X.Y.Z
#   CURRENT_PROJECT_VERSION=N
# which callers read into quoted variables, never split on spaces.
set -eu
REPO=$(cd "$(dirname "$0")/../.." && pwd)
VERSION=${RELEASE_VERSION:-$("$REPO/scripts/changelog.sh" version)}
if ! printf '%s\n' "$VERSION" | grep -Eqx '[0-9]+\.[0-9]+\.[0-9]+(-beta\.[1-9][0-9]*)?'; then
    echo "Error: expected an X.Y.Z or X.Y.Z-beta.N release version, got $VERSION" >&2
    exit 1
fi
BUILD=$(git -C "$REPO" rev-list --count HEAD)
case "$BUILD" in '' | *[!0-9]*) echo "Error: invalid build number $BUILD" >&2; exit 1 ;; esac
printf 'MARKETING_VERSION=%s\nCURRENT_PROJECT_VERSION=%s\n' "${VERSION%%-*}" "$BUILD"
