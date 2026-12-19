#!/usr/bin/env bash
set -euo pipefail

if [[ $# -ne 5 ]]; then
  echo "Usage: verify-app-bundle.sh APP_PATH EXPECTED_BUNDLE_ID EXPECTED_VERSION EXPECTED_BUILD SIGN_MODE" >&2
  exit 64
fi

APP="$1"
EXPECTED_ID="$2"
EXPECTED_VERSION="$3"
EXPECTED_BUILD="$4"
SIGN_MODE="$5"
CODESIGN_BIN="${CODESIGN_BIN:-codesign}"
FILE_BIN="${FILE_BIN:-file}"
VTOOL_BIN="${VTOOL_BIN:-/usr/bin/xcrun}"

[[ "$SIGN_MODE" == "development" || "$SIGN_MODE" == "ad-hoc" || "$SIGN_MODE" == "none" ]] || {
  echo "Unknown signing mode." >&2
  exit 64
}
[[ -d "$APP" && ! -L "$APP" ]] || {
  echo "App path must be a non-symlinked directory." >&2
  exit 66
}

PLIST="$APP/Contents/Info.plist"
plutil -lint "$PLIST" >&2
test "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$PLIST")" = "$EXPECTED_ID"
test "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$PLIST")" = "$EXPECTED_VERSION"
test "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$PLIST")" = "$EXPECTED_BUILD"
test "$(/usr/libexec/PlistBuddy -c 'Print :LSMinimumSystemVersion' "$PLIST")" = "26.0"
test -x "$APP/Contents/MacOS/LocalMeetingRecorder"
"$FILE_BIN" "$APP/Contents/MacOS/LocalMeetingRecorder" | grep -q 'arm64'
HELPER="$APP/Contents/Helpers/recorderctl"
test -x "$HELPER"
"$FILE_BIN" "$HELPER" | grep -q 'arm64'
HELPER_BUILD_INFO="$("$VTOOL_BIN" vtool -show-build "$HELPER")"
printf '%s\n' "$HELPER_BUILD_INFO" | grep -Eq '^[[:space:]]*platform MACOS$'
printf '%s\n' "$HELPER_BUILD_INFO" | grep -Eq '^[[:space:]]*minos 26\.0$'
test -f "$APP/Contents/Resources/AppIcon.icns"
test ! -e "$APP/Contents/Resources/live_captions.py"
test ! -e "$APP/Contents/Resources/google_live_captions.py"
test -f "$APP/Contents/Resources/qwen_live_captions.py"
test -f "$APP/Contents/Resources/dialogue_captions.py"
test -f "$APP/Contents/Resources/remote_speakers.py"
test -f "$APP/Contents/Resources/postcall_diarize.py"
test ! -e "$APP/Contents/Resources/transcribe-openai-compatible.sh"
test ! -e "$APP/Contents/Resources/transcribe-qwen-asr.sh"
test ! -e "$APP/Contents/Resources/openai_asr_longform.py"
test -f "$APP/Contents/Resources/LICENSE"
test -f "$APP/Contents/Resources/THIRD_PARTY_NOTICES.md"
PRIVACY_MANIFEST="$APP/Contents/Resources/PrivacyInfo.xcprivacy"
plutil -lint "$PRIVACY_MANIFEST" >&2
if ! /usr/bin/python3 - "$PRIVACY_MANIFEST" <<'PY'
import plistlib
import sys
from pathlib import Path

with Path(sys.argv[1]).open("rb") as stream:
    manifest = plistlib.load(stream)
disk_space_entry = {
    "NSPrivacyAccessedAPIType": "NSPrivacyAccessedAPICategoryDiskSpace",
    "NSPrivacyAccessedAPITypeReasons": ["E174.1"],
}
if disk_space_entry not in manifest.get("NSPrivacyAccessedAPITypes", []):
    raise SystemExit(1)
PY
then
  echo "Privacy manifest must declare disk-space reason E174.1." >&2
  exit 70
fi
test ! -e "$APP/Contents/Resources/release-manifest.json"
test "$(<"$APP/Contents/Resources/.lmr-build-owner")" = "local.meeting.recorder.build-app.v1"

FORBIDDEN_BUNDLE_CONTENT="$(
  /usr/bin/find "$APP/Contents" -mindepth 1 \
    \( \
      -name 'Tests' -o \
      -name 'ManualFixtures' -o \
      -name 'contracts' -o \
      -name '*.schema.json' -o \
      -name 'recording-info-v*.json' -o \
      -name 'meeting-intelligence-v*.json' -o \
      -iname 'meeting_intelligence_provider.py' -o \
      -iname '*.py' -o \
      -iname '*.pyc' -o \
      -iname '__pycache__' -o \
      -iname 'python*' -o \
      -iname 'ffmpeg' -o \
      -iname 'ffprobe' -o \
      -iname 'transcribe-openai-compatible.sh' -o \
      -iname 'transcribe-qwen-asr.sh' -o \
      -iname 'openai_asr_longform.py' \
    \) \
    ! -path "$APP/Contents/Resources/qwen_live_captions.py" \
    ! -path "$APP/Contents/Resources/dialogue_captions.py" \
    ! -path "$APP/Contents/Resources/remote_speakers.py" \
    ! -path "$APP/Contents/Resources/postcall_diarize.py" \
    ! -path "$APP/Contents/Resources/your_dot_bridge.py" \
    ! -path "$APP/Contents/Resources/qwen_forced_aligner.py" \
    -print -quit
)"
if [[ -n "$FORBIDDEN_BUNDLE_CONTENT" ]]; then
  echo "Forbidden test, contract, or runtime helper in app Contents." >&2
  exit 70
fi

test -f "$APP/Contents/Resources/qwen_forced_aligner.py"
test ! -L "$APP/Contents/Resources/qwen_forced_aligner.py"

# The optional Your dot connector runs separately through Secure MCP Tunnel.
if [[ -e "$APP/Contents/Resources/your_dot_bridge.py" ]]; then
  test -f "$APP/Contents/Resources/your_dot_bridge.py"
  test ! -L "$APP/Contents/Resources/your_dot_bridge.py"
  test -f "$APP/Contents/Resources/your-dot-setup.md"
fi

if [[ "$SIGN_MODE" != "none" ]]; then
  "$CODESIGN_BIN" --verify --deep --strict "$APP" >&2
  SIGNING_METADATA="$("$CODESIGN_BIN" -d --verbose=4 "$APP" 2>&1 | tr -d '\r')"
  if [[ "$SIGN_MODE" == "development" ]]; then
    [[ "$SIGNING_METADATA" == *"Authority=Apple Development:"* ]] || exit 70
    "$CODESIGN_BIN" --verify --strict -R="identifier \"$EXPECTED_ID\" and anchor apple generic and certificate leaf[field.1.2.840.113635.100.6.1.2] exists" "$APP"
  else
    if ! printf '%s\n' "$SIGNING_METADATA" | grep -Eq '^[[:space:]]*Signature=adhoc[[:space:]]*$'; then
      echo "Expected an ad-hoc app signature." >&2
      exit 70
    fi
    TEAM_IDENTIFIER_LINES="$(printf '%s\n' "$SIGNING_METADATA" | grep -E '^[[:space:]]*TeamIdentifier=' || true)"
    if [[ -n "$TEAM_IDENTIFIER_LINES" ]] && printf '%s\n' "$TEAM_IDENTIFIER_LINES" | grep -Evq '^[[:space:]]*TeamIdentifier=not set[[:space:]]*$'; then
      echo "Ad-hoc app signature must not carry a team identifier." >&2
      exit 70
    fi
  fi
  ENTITLEMENT_DUMP="$(mktemp "${TMPDIR:-/tmp}/lmr-entitlements.XXXXXX")"
  trap 'rm -f "$ENTITLEMENT_DUMP"' EXIT
  "$CODESIGN_BIN" -d --entitlements :- "$APP" > "$ENTITLEMENT_DUMP" 2>/dev/null
  if ! /usr/bin/python3 - "$ENTITLEMENT_DUMP" <<'PY'
import plistlib
import sys
from pathlib import Path

with Path(sys.argv[1]).open("rb") as stream:
    entitlements = plistlib.load(stream)
if entitlements != {"com.apple.security.device.audio-input": True}:
    raise SystemExit(1)
PY
  then
    echo "App entitlements must contain only Audio Input." >&2
    exit 70
  fi
else
  if "$CODESIGN_BIN" -dv "$APP" >/dev/null 2>&1; then
    echo "Unsigned staging bundle unexpectedly has a signature." >&2
    exit 70
  fi
fi
