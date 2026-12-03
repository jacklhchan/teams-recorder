#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP_NAME="Local Meeting Recorder"
SOURCE_APP="$ROOT_DIR/build/$APP_NAME.app"
TARGET_APP="/Applications/$APP_NAME.app"

"$ROOT_DIR/scripts/build-app.sh" --configuration release \
  --bundle-id local.meeting.recorder --bundle-name "$APP_NAME" \
  --output "$SOURCE_APP" --sign ad-hoc >/dev/null

osascript -e 'tell application "Local Meeting Recorder" to quit' 2>/dev/null || true
pkill -f '/Applications/Local Meeting Recorder.app/Contents/MacOS/LocalMeetingRecorder' 2>/dev/null || true
sleep 1

rm -rf "$TARGET_APP"
cp -R "$SOURCE_APP" "$TARGET_APP"
codesign --verify --deep --strict "$TARGET_APP"

echo "Installed: $TARGET_APP"
open -R "$TARGET_APP"
