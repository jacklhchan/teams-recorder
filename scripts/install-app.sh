#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP_NAME="Local Meeting Recorder"
TARGET_APP="/Applications/$APP_NAME.app"
version=""
build=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --version) version="${2:?Missing version}"; shift 2 ;;
    --build-number) build="${2:?Missing build number}"; shift 2 ;;
    *) echo "Usage: install-app.sh [--version X.Y.Z --build-number N]" >&2; exit 64 ;;
  esac
done
if [[ -z "$version" && -z "$build" ]]; then
  tag="$(git -C "$ROOT_DIR" describe --exact-match --tags --match 'staging-*' HEAD 2>/dev/null || true)"
  if [[ "$tag" =~ ^staging-([0-9]+\.[0-9]+\.[0-9]+)-([1-9][0-9]*)$ ]] &&
     [[ -z "$(git -C "$ROOT_DIR" status --porcelain -- Sources Config Package.swift scripts)" ]]; then
    version="${BASH_REMATCH[1]}"
    build="${BASH_REMATCH[2]}"
  else
    echo "Pass --version and --build-number for an untagged or modified build." >&2
    exit 64
  fi
fi
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ && "$build" =~ ^[1-9][0-9]*$ ]] || { echo "Invalid version or build number." >&2; exit 64; }

# Build on the destination filesystem, retaining the current bundle until verified.
stage="$(mktemp -d "/Applications/.recorder-install.XXXXXXXX")"
candidate="$stage/$APP_NAME.app"
cleanup() {
  # An interrupted exchange leaves the previous app at candidate. Preserve it.
  if [[ ! -e "$stage/exchanging" ]]; then rm -rf "$stage"; fi
}
trap cleanup EXIT
"$ROOT_DIR/scripts/build-app.sh" --configuration release --version "$version" --build-number "$build" \
  --bundle-id local.meeting.recorder --bundle-name "$APP_NAME" \
  --output "$candidate" --sign development >/dev/null
"$ROOT_DIR/scripts/verify-app-bundle.sh" "$candidate" local.meeting.recorder "$version" "$build" development
/usr/bin/swift "$ROOT_DIR/scripts/replace-installed-app.swift" "$candidate" "$TARGET_APP"
echo "Installed $version ($build): $TARGET_APP"
open -R "$TARGET_APP"
