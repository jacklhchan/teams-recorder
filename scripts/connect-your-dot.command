#!/bin/bash
set -euo pipefail

# Interactive, foreground setup. The runtime key stays in this Terminal's
# environment and is never saved to a file, argv, shell history, or the repo.
DOT_TASK_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DOT_CLIENT="$DOT_TASK_ROOT/build/tools/openai-tunnel-client/tunnel-client"
DOT_BRIDGE="/Applications/Local Meeting Recorder Staging.app/Contents/Resources/your_dot_bridge.py"
DOT_PROFILE_DIR="$HOME/Library/Application Support/Local Meeting Recorder/Your dot Tunnel"

test -x "$DOT_CLIENT" || { echo "The verified official Tunnel client is missing."; exit 1; }
test -f "$DOT_BRIDGE" || { echo "Install Recorder 368 or newer first."; exit 1; }
/usr/bin/python3 -c 'from zoneinfo import ZoneInfo; ZoneInfo("Asia/Hong_Kong")'

if [[ "${1:-}" == "--check" ]]; then
  echo "Local prerequisites ready. No Tunnel has been started."
  exit 0
fi
[[ -t 0 ]] || { echo "Open this .command file in Terminal for private key entry."; exit 1; }
printf '%s\n' 'Create Recorder Your dot in Safari first, then enter its Tunnel ID.'
if [[ -n "${1:-}" ]]; then
  DOT_TUNNEL_ID="$1"
else
  read -r -p 'Tunnel ID: ' DOT_TUNNEL_ID
fi
[[ "$DOT_TUNNEL_ID" =~ ^tunnel_[a-zA-Z0-9]+$ ]] || { echo "Invalid Tunnel ID."; exit 1; }
read -r -s -p 'OpenAI runtime API key (hidden; not saved): ' CONTROL_PLANE_API_KEY
printf '\n'
[[ "$CONTROL_PLANE_API_KEY" == sk-* ]] || { echo "A runtime API key is required."; exit 1; }
export CONTROL_PLANE_API_KEY
umask 077
[[ ! -L "$DOT_PROFILE_DIR" ]] || { echo "Unsafe profile directory."; exit 1; }
mkdir -p "$DOT_PROFILE_DIR"
chmod 700 "$DOT_PROFILE_DIR"
DOT_PROFILE="recorder-dot-${DOT_TUNNEL_ID#tunnel_}"
if [[ ! -e "$DOT_PROFILE_DIR/$DOT_PROFILE.yaml" ]]; then
  "$DOT_CLIENT" init --sample sample_mcp_stdio_local \
    --profile "$DOT_PROFILE" --profile-dir "$DOT_PROFILE_DIR" \
    --tunnel-id "$DOT_TUNNEL_ID" --health-listen-addr 127.0.0.1:0 \
    --mcp-command "/usr/bin/python3 '$DOT_BRIDGE'"
fi
"$DOT_CLIENT" doctor --profile "$DOT_PROFILE" --profile-dir "$DOT_PROFILE_DIR" --explain
printf '%s\n' 'Starting the Recorder Tunnel. Keep this Terminal open while using Your dot.' \
  'In ChatGPT Plugins, add Recorder Your dot with this Tunnel ID and approve access.' \
  'Then ask Your dot to subscribe to transcript.shared.'
exec "$DOT_CLIENT" run --profile "$DOT_PROFILE" --profile-dir "$DOT_PROFILE_DIR"
