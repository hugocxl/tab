#!/bin/bash
# Builds and (re)launches this checkout's debug app. Usage: scripts/run-dev.sh
# Each worktree's build is its own app (see bundle.sh), so this quits only this
# checkout's build and leaves other worktrees' builds and the release app alone.
# A new worktree profile starts with a copy of the main Tab Dev profile's
# settings, so remote servers and preferences carry over. A worktree profile
# without agent providers gets a copy of the ones last saved by any Tab or Tab
# Dev profile, so they are added once rather than per worktree.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP="$("$ROOT/scripts/bundle.sh" debug | tail -1)"
INFO="$APP/Contents/Info.plist"
BUNDLE_ID="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$INFO")"
APP_NAME="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleName' "$INFO")"
SUPPORT="$HOME/Library/Application Support"
PROFILE="$SUPPORT/$APP_NAME"

if [ "$APP_NAME" != "Tab Dev" ] && [ ! -d "$PROFILE" ]; then
    mkdir -m 700 -p "$PROFILE"
    for file in settings.json server.json; do
        if [ -f "$SUPPORT/Tab Dev/$file" ]; then install -m 600 "$SUPPORT/Tab Dev/$file" "$PROFILE/$file"; fi
    done
fi
if [ "$APP_NAME" != "Tab Dev" ] && [ ! -f "$PROFILE/agent-providers.json" ]; then
    mkdir -m 700 -p "$PROFILE"
    LATEST=""
    LATEST_TIME=0
    for candidate in "$SUPPORT"/Tab/agent-providers.json "$SUPPORT"/Tab\ Dev*/agent-providers.json; do
        [ -f "$candidate" ] || continue
        modified="$(stat -f %m "$candidate")"
        if [ "$modified" -gt "$LATEST_TIME" ]; then LATEST="$candidate"; LATEST_TIME="$modified"; fi
    done
    if [ -n "$LATEST" ]; then install -m 600 "$LATEST" "$PROFILE/agent-providers.json"; fi
fi

osascript -e 'on run argv' -e 'quit app id (item 1 of argv)' -e 'end run' -- "$BUNDLE_ID" 2>/dev/null || true
for _ in $(seq 50); do
    pgrep -f "^$APP/Contents/MacOS/TabDesktop" >/dev/null || break
    sleep 0.1
done
# Shells inside Tab export the profile they belong to; the dev app must pick its own.
env -u TAB_DIR -u TAB_AGENT_ID -u TAB_SERVER_ID -u TAB_SERVER_BIN -u TAB_SESSION_ID open "$APP"
echo "$APP_NAME: $PROFILE"
