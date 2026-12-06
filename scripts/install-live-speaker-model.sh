#!/bin/bash
# Install CAM++ for the local 16 kHz Teams caption worker.
set -euo pipefail
root="${HOME}/Library/Application Support/Local Meeting Recorder/Live Speech 1"
python="${RECORDER_CAPTION_PYTHON:-}"
if [[ -z "$python" ]]; then
  for candidate in "$root/python/bin/python3" "$root"/python/bin/python3.[0-9]* "$root/python/bin/python"; do
    if [[ -x "$candidate" && -f "$candidate" && "$candidate" != *-config ]]; then
      python="$candidate"
      break
    fi
  done
fi
[[ -n "$python" && -x "$python" ]] || { echo 'Install the local speech runtime first.' >&2; exit 1; }
"$python" -I -B -c 'import numpy, onnxruntime'
mkdir -p "$root/model"
scratch=$(mktemp "$root/model/.remote-speaker.XXXXXX")
trap 'rm -f "$scratch"' EXIT
if [[ $# -eq 0 ]]; then
  curl --fail --location --proto '=https' --proto-redir '=https' --retry 2 'https://github.com/k2-fsa/sherpa-onnx/releases/download/speaker-recongition-models/3dspeaker_speech_campplus_sv_zh_en_16k-common_advanced.onnx' --output "$scratch"
elif [[ $# -eq 1 ]]; then
  cp "$1" "$scratch"
else
  echo 'Usage: install-live-speaker-model.sh [downloaded-model.onnx]' >&2
  exit 2
fi
expected=53cab20ba8f2eb2f6e2d89ecc18e88ef3222169b61b4419cbc13666744a4574b
actual=$(shasum -a 256 "$scratch" | cut -d ' ' -f 1)
[[ "$actual" == "$expected" ]] || { echo 'Unexpected model checksum.' >&2; exit 1; }
chmod 600 "$scratch"
mv -f "$scratch" "$root/model/remote-speaker-campplus.onnx"
