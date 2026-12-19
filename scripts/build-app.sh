#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP_EXECUTABLE="LocalMeetingRecorder"
HELPER_EXECUTABLE="recorderctl"
CONFIGURATION="debug"
VERSION="0.1.0"
BUILD_NUMBER="1"
BUNDLE_ID="local.meeting.recorder.staging"
BUNDLE_NAME="Local Meeting Recorder Staging"
OUTPUT="$ROOT_DIR/build/Local Meeting Recorder Staging.app"
SIGN_MODE=""
PREVIOUS_REQUIREMENT=""
OWNER_MARKER_NAME=".lmr-build-owner"
OWNER_MARKER_VALUE="local.meeting.recorder.build-app.v1"
SWIFT_BIN="${SWIFT_BIN:-swift}"
CODESIGN_BIN="${CODESIGN_BIN:-codesign}"

usage() {
  cat >&2 <<'USAGE'
Usage: build-app.sh [options]
  --configuration debug|release
  --version X.Y.Z
  --build-number N
  --bundle-id IDENTIFIER
  --bundle-name NAME
  --output PATH
  --sign development|ad-hoc|none
USAGE
}

die_usage() {
  echo "$1" >&2
  usage
  exit 64
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --configuration) [[ $# -ge 2 ]] || die_usage "Missing configuration"; CONFIGURATION="$2"; shift 2 ;;
    --version) [[ $# -ge 2 ]] || die_usage "Missing version"; VERSION="$2"; shift 2 ;;
    --build-number) [[ $# -ge 2 ]] || die_usage "Missing build number"; BUILD_NUMBER="$2"; shift 2 ;;
    --bundle-id) [[ $# -ge 2 ]] || die_usage "Missing bundle identifier"; BUNDLE_ID="$2"; shift 2 ;;
    --bundle-name) [[ $# -ge 2 ]] || die_usage "Missing bundle name"; BUNDLE_NAME="$2"; shift 2 ;;
    --output) [[ $# -ge 2 ]] || die_usage "Missing output path"; OUTPUT="$2"; shift 2 ;;
    --sign) [[ $# -ge 2 ]] || die_usage "Missing sign mode"; SIGN_MODE="$2"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) die_usage "Unknown option: $1" ;;
  esac
done

[[ "$CONFIGURATION" == "debug" || "$CONFIGURATION" == "release" ]] || die_usage "Configuration must be debug or release."
[[ "$VERSION" =~ ^[0-9]+(\.[0-9]+){1,2}$ ]] || die_usage "Version must contain two or three numeric components."
[[ "$BUILD_NUMBER" =~ ^[1-9][0-9]*$ ]] || die_usage "Build number must be a positive integer."
[[ "$BUNDLE_ID" =~ ^[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+$ ]] || die_usage "Bundle identifier is invalid."
[[ -n "$BUNDLE_NAME" ]] || die_usage "Bundle name cannot be empty."
# A daily update must continue to satisfy the installed development build's identity.
INSTALLED_APP="$HOME/Applications/$BUNDLE_NAME.app"
if [[ -d "$INSTALLED_APP" && "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$INSTALLED_APP/Contents/Info.plist")" == "$BUNDLE_ID" ]]; then
  installed_signature="$("$CODESIGN_BIN" -dv --verbose=2 "$INSTALLED_APP" 2>&1 || true)"
  if [[ "$installed_signature" == *"Authority=Apple Development:"* ]]; then
    PREVIOUS_REQUIREMENT="$("$CODESIGN_BIN" -d -r- "$INSTALLED_APP" 2>&1 | sed -n 's/^designated => //p')"
    [[ -n "$PREVIOUS_REQUIREMENT" ]] || die_usage "Cannot verify installed Recorder signing identity."
    SIGN_MODE="${SIGN_MODE:-development}"
  fi
fi
SIGN_MODE="${SIGN_MODE:-ad-hoc}"
[[ "$SIGN_MODE" == "development" || "$SIGN_MODE" == "ad-hoc" || "$SIGN_MODE" == "none" ]] || die_usage "Unknown signing mode."

[[ "$OUTPUT" == *.app ]] || die_usage "Output path must end in .app."
[[ "$(basename "$OUTPUT")" != ".app" ]] || die_usage "Output app name cannot be empty."
[[ "$OUTPUT" != "/" ]] || die_usage "Output path cannot be the filesystem root."

OUTPUT="$(
  /usr/bin/python3 - "$OUTPUT" <<'PY'
import os
import sys
from pathlib import Path

candidate = Path(os.path.abspath(os.path.expanduser(sys.argv[1])))
for component in (candidate, *candidate.parents):
    if component.is_symlink():
        print("Output path cannot contain symbolic links.", file=sys.stderr)
        raise SystemExit(73)
print(candidate)
PY
)"

if [[ -e "$OUTPUT" ]]; then
  MARKER="$OUTPUT/Contents/Resources/$OWNER_MARKER_NAME"
  if [[ ! -d "$OUTPUT" || ! -f "$MARKER" || "$(<"$MARKER")" != "$OWNER_MARKER_VALUE" ]]; then
    echo "Refusing to replace an output not owned by build-app.sh." >&2
    exit 73
  fi
fi

export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
cd "$ROOT_DIR"
echo "Building $CONFIGURATION app binary" >&2
"$SWIFT_BIN" build -c "$CONFIGURATION" --arch arm64 >&2
BIN_DIR="$("$SWIFT_BIN" build -c "$CONFIGURATION" --arch arm64 --show-bin-path)"
BINARY_PATH="$BIN_DIR/$APP_EXECUTABLE"
HELPER_BINARY_PATH="$BIN_DIR/$HELPER_EXECUTABLE"
[[ -x "$BINARY_PATH" ]] || {
  echo "Built executable not found: $BINARY_PATH" >&2
  exit 70
}
[[ -x "$HELPER_BINARY_PATH" ]] || {
  echo "Built helper executable not found: $HELPER_BINARY_PATH" >&2
  exit 70
}

OUTPUT_PARENT="$(dirname "$OUTPUT")"
mkdir -p "$OUTPUT_PARENT"
TEMP_ROOT="$(mktemp -d "$OUTPUT_PARENT/.lmr-build.XXXXXX")"
TEMP_OUTPUT="$TEMP_ROOT/$(basename "$OUTPUT")"
PREVIOUS_OUTPUT=""
cleanup() {
  if [[ -n "$PREVIOUS_OUTPUT" && -e "$PREVIOUS_OUTPUT" && ! -e "$OUTPUT" ]]; then
    mv "$PREVIOUS_OUTPUT" "$OUTPUT"
  fi
  rm -rf "$TEMP_ROOT"
}
trap cleanup EXIT

CONTENTS_DIR="$TEMP_OUTPUT/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"
RESOURCES_DIR="$CONTENTS_DIR/Resources"
HELPERS_DIR="$CONTENTS_DIR/Helpers"
mkdir -p "$MACOS_DIR" "$RESOURCES_DIR" "$HELPERS_DIR"
printf '%s' "$OWNER_MARKER_VALUE" > "$RESOURCES_DIR/$OWNER_MARKER_NAME"

cp "$BINARY_PATH" "$MACOS_DIR/$APP_EXECUTABLE"
cp "$HELPER_BINARY_PATH" "$HELPERS_DIR/$HELPER_EXECUTABLE"
if [[ "$CONFIGURATION" == "release" ]]; then
  STRIP_BIN="$(/usr/bin/xcrun --find strip)"
  [[ "$STRIP_BIN" == /* && -x "$STRIP_BIN" ]] || {
    echo "Xcode strip tool must be an absolute executable path." >&2
    exit 70
  }
  "$STRIP_BIN" -S "$MACOS_DIR/$APP_EXECUTABLE"
  "$STRIP_BIN" -S "$HELPERS_DIR/$HELPER_EXECUTABLE"
fi
cp "$ROOT_DIR/Assets/AppIcon.icns" "$RESOURCES_DIR/AppIcon.icns"
cp "$ROOT_DIR/LICENSE" "$RESOURCES_DIR/LICENSE"
cp "$ROOT_DIR/THIRD_PARTY_NOTICES.md" "$RESOURCES_DIR/THIRD_PARTY_NOTICES.md"
cp "$ROOT_DIR/Config/PrivacyInfo.xcprivacy" "$RESOURCES_DIR/PrivacyInfo.xcprivacy"
cp "$ROOT_DIR/scripts/qwen_forced_aligner.py" "$RESOURCES_DIR/qwen_forced_aligner.py"
cp "$ROOT_DIR/scripts/qwen_live_captions.py" "$RESOURCES_DIR/qwen_live_captions.py"
cp "$ROOT_DIR/scripts/dialogue_captions.py" "$RESOURCES_DIR/dialogue_captions.py"
cp "$ROOT_DIR/scripts/remote_speakers.py" "$RESOURCES_DIR/remote_speakers.py"
cp "$ROOT_DIR/scripts/postcall_diarize.py" "$RESOURCES_DIR/postcall_diarize.py"
cp "$ROOT_DIR/scripts/your_dot_bridge.py" "$RESOURCES_DIR/your_dot_bridge.py"
cp "$ROOT_DIR/docs/your-dot-setup.md" "$RESOURCES_DIR/your-dot-setup.md"

PLIST="$CONTENTS_DIR/Info.plist"
/usr/bin/python3 - "$PLIST" "$BUNDLE_ID" "$BUNDLE_NAME" "$VERSION" "$BUILD_NUMBER" <<'PY'
import plistlib
import sys
from pathlib import Path

path, bundle_id, bundle_name, version, build = sys.argv[1:]
document = {
    "CFBundleDevelopmentRegion": "en",
    "CFBundleExecutable": "LocalMeetingRecorder",
    "CFBundleIdentifier": bundle_id,
    "CFBundleIconFile": "AppIcon",
    "CFBundleInfoDictionaryVersion": "6.0",
    "CFBundleName": bundle_name,
    "CFBundlePackageType": "APPL",
    "CFBundleShortVersionString": version,
    "CFBundleVersion": build,
    "LSMinimumSystemVersion": "26.0",
    "NSHighResolutionCapable": True,
    "NSMicrophoneUsageDescription": "Local Meeting Recorder needs microphone access to record your selected mic input.",
    "NSDownloadsFolderUsageDescription": "Local Meeting Recorder reads and saves recordings in your Downloads folder.",
    "NSScreenCaptureUsageDescription": "Local Meeting Recorder captures system or selected app audio without changing your Mac output.",
}
with Path(path).open("wb") as stream:
    plistlib.dump(document, stream, sort_keys=True)
PY
plutil -lint "$PLIST" >&2

if [[ "$SIGN_MODE" != "none" ]]; then
  identity="-"
  if [[ "$SIGN_MODE" == "development" ]]; then
    identity="${RECORDER_SIGNING_IDENTITY:-Apple Development}"
  fi
  ENTITLEMENTS="$ROOT_DIR/Config/LocalMeetingRecorder.entitlements"
  "$CODESIGN_BIN" --force --sign "$identity" --timestamp=none "$HELPERS_DIR/$HELPER_EXECUTABLE" >&2
  "$CODESIGN_BIN" --force --sign "$identity" --timestamp=none --entitlements "$ENTITLEMENTS" "$MACOS_DIR/$APP_EXECUTABLE" >&2
  "$CODESIGN_BIN" --force --sign "$identity" --timestamp=none --entitlements "$ENTITLEMENTS" "$TEMP_OUTPUT" >&2
  "$CODESIGN_BIN" --verify --deep --strict "$TEMP_OUTPUT" >&2
  if [[ -n "$PREVIOUS_REQUIREMENT" && "$SIGN_MODE" == "development" ]]; then
    "$CODESIGN_BIN" --verify --strict -R="$PREVIOUS_REQUIREMENT" "$TEMP_OUTPUT" >&2
  fi
else
  "$CODESIGN_BIN" --remove-signature "$HELPERS_DIR/$HELPER_EXECUTABLE" >/dev/null 2>&1 || true
  "$CODESIGN_BIN" --remove-signature "$MACOS_DIR/$APP_EXECUTABLE" >/dev/null 2>&1 || true
  if "$CODESIGN_BIN" -dv "$TEMP_OUTPUT" >/dev/null 2>&1; then
    echo "Unsigned staging bundle unexpectedly has a signature." >&2
    exit 70
  fi
fi

if [[ -e "$OUTPUT" ]]; then
  PREVIOUS_OUTPUT="${OUTPUT}.previous-$$"
  [[ ! -e "$PREVIOUS_OUTPUT" && ! -L "$PREVIOUS_OUTPUT" ]] || {
    echo "Temporary backup path already exists." >&2
    exit 73
  }
  mv "$OUTPUT" "$PREVIOUS_OUTPUT"
fi
mv "$TEMP_OUTPUT" "$OUTPUT"
if [[ -n "$PREVIOUS_OUTPUT" ]]; then
  rm -rf "$PREVIOUS_OUTPUT"
  PREVIOUS_OUTPUT=""
fi
printf '%s\n' "$OUTPUT"
