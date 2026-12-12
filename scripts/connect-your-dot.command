#!/bin/bash
set -euo pipefail

# Interactive, foreground setup. The runtime key stays in this Terminal's
# environment and is never saved to a file, argv, shell history, or the repo.
DOT_TASK_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DOT_CLIENT="${RECORDER_TUNNEL_CLIENT:-}"
if [[ -z "$DOT_CLIENT" ]]; then
  DOT_CLIENT="$DOT_TASK_ROOT/build/tools/openai-tunnel-client/tunnel-client"
  [[ -x "$DOT_CLIENT" ]] || DOT_CLIENT="$(command -v tunnel-client || true)"
fi
DOT_SYNTHETIC=0
if [[ "${1:-}" == "--synthetic-probe" ]]; then
  DOT_SYNTHETIC=1
  shift
fi
DOT_BRIDGE=""
if [[ "$DOT_SYNTHETIC" == 1 ]]; then
  DOT_BRIDGE="$DOT_TASK_ROOT/scripts/your_dot_bridge.py"
elif [[ -n "${RECORDER_APP_PATH:-}" ]]; then
  DOT_BRIDGE="$RECORDER_APP_PATH/Contents/Resources/your_dot_bridge.py"
else
  for base in "$HOME/Applications" /Applications; do
    for name in "Local Meeting Recorder" "Local Meeting Recorder Staging"; do
      candidate="$base/$name.app/Contents/Resources/your_dot_bridge.py"
      if [[ -f "$candidate" ]]; then DOT_BRIDGE="$candidate"; break 2; fi
    done
  done
fi
DOT_PYTHON="${RECORDER_DOT_PYTHON:-$(command -v python3 || true)}"
DOT_PROFILE_DIR="$HOME/Library/Application Support/Local Meeting Recorder/Your dot Tunnel"

[[ "$DOT_CLIENT" == /* && -x "$DOT_CLIENT" ]] || { echo "Set RECORDER_TUNNEL_CLIENT to your verified tunnel-client executable."; exit 1; }
[[ "$DOT_BRIDGE" == /* && -f "$DOT_BRIDGE" ]] || { echo "Set RECORDER_APP_PATH to the installed Recorder app."; exit 1; }
[[ "$DOT_PYTHON" == /* && -x "$DOT_PYTHON" ]] || { echo "Set RECORDER_DOT_PYTHON to Python 3.9 or newer."; exit 1; }
"$DOT_PYTHON" -I -c 'from zoneinfo import ZoneInfo; ZoneInfo("Asia/Hong_Kong")'
DOT_ARGS=("$DOT_PYTHON" -I -B "$DOT_BRIDGE")
if [[ "$DOT_SYNTHETIC" == 1 ]]; then
  DOT_PROBE_DIR="$(mktemp -d "${TMPDIR:-/tmp}/recorder-dot-probe.XXXXXXXX")"
  trap 'rm -rf -- "$DOT_PROBE_DIR"' EXIT
  DOT_PROFILE_DIR="$DOT_PROBE_DIR/profile"
  "$DOT_PYTHON" -I -B "$DOT_BRIDGE" --create-synthetic-probe "$DOT_PROBE_DIR/outbox"
  DOT_ARGS+=(--outbox "$DOT_PROBE_DIR/outbox")
fi
DOT_COMMAND="$("$DOT_PYTHON" -I -c 'import shlex, sys; print(shlex.join(sys.argv[1:]))' "${DOT_ARGS[@]}")"

if [[ "${1:-}" == "--check" ]]; then
  echo "Local prerequisites ready. No Tunnel has been started."
  exit 0
fi
[[ -t 0 ]] || { echo "Open this .command file in Terminal for private key entry."; exit 1; }
if [[ "$DOT_SYNTHETIC" == 1 ]]; then
  echo "Enter the ID of a dedicated test Tunnel connected only to your synthetic-test plugin."
else
  echo "Create Recorder Your dot in Safari first, then enter its Tunnel ID."
fi
if [[ -n "${1:-}" ]]; then
  DOT_TUNNEL_ID="$1"
else
  read -r -p 'Tunnel ID: ' DOT_TUNNEL_ID
fi
if [[ ! "$DOT_TUNNEL_ID" =~ ^tunnel_[a-zA-Z0-9]+$ && ! "$DOT_TUNNEL_ID" =~ ^tunnel_[a-z0-9]{4}_[a-z0-9]{32}$ ]]; then
  echo "Invalid Tunnel ID."
  exit 1
fi
read -r -s -p 'OpenAI runtime API key (hidden; not saved): ' CONTROL_PLANE_API_KEY
printf '\n'
[[ "$CONTROL_PLANE_API_KEY" == sk-* ]] || { echo "A runtime API key is required."; exit 1; }
export CONTROL_PLANE_API_KEY
umask 077
[[ ! -L "$DOT_PROFILE_DIR" ]] || { echo "Unsafe profile directory."; exit 1; }
mkdir -p "$DOT_PROFILE_DIR"
chmod 700 "$DOT_PROFILE_DIR"
# Older generated profiles contain a fixed app path. Give each installation its
# own generated profile so moves and explicit overrides take effect immediately.
DOT_LOCATION="$(printf '%s' "$DOT_COMMAND" | /usr/bin/shasum -a 256 | /usr/bin/cut -c1-12)"
DOT_PROFILE="recorder-dot-${DOT_TUNNEL_ID#tunnel_}-$DOT_LOCATION"
if [[ ! -e "$DOT_PROFILE_DIR/$DOT_PROFILE.yaml" ]]; then
  "$DOT_CLIENT" init --sample sample_mcp_stdio_local \
    --profile "$DOT_PROFILE" --profile-dir "$DOT_PROFILE_DIR" \
    --tunnel-id "$DOT_TUNNEL_ID" --health-listen-addr 127.0.0.1:0 \
    --mcp-command "$DOT_COMMAND"
fi
"$DOT_CLIENT" doctor --profile "$DOT_PROFILE" --profile-dir "$DOT_PROFILE_DIR" --explain
if [[ "$DOT_SYNTHETIC" == 1 ]]; then
  echo "Keep this Terminal open. In a separate Your dot conversation, enable only your test plugin and subscribe to transcript.shared."
  "$DOT_CLIENT" run --profile "$DOT_PROFILE" --profile-dir "$DOT_PROFILE_DIR"
else
  printf '%s\n' 'Starting the Recorder Tunnel. Keep this Terminal open while using Your dot.' \
    'In ChatGPT Plugins, add Recorder Your dot with this Tunnel ID and approve access.' \
    'Then ask Your dot to subscribe to transcript.shared.'
  exec "$DOT_CLIENT" run --profile "$DOT_PROFILE" --profile-dir "$DOT_PROFILE_DIR"
fi
