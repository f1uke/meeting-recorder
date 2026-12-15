#!/usr/bin/env bash
# Sets up Paxa PoopeyASR for live dictation in the Meeting app, on this Mac.
#
# Builds a Python venv and downloads the int8 weights into
#   ~/Library/Application Support/dev.fluke.meeting/PoopeyASR/{venv,model}
# The app looks there and runs its bundled poopeyasr_sidecar.py with that venv.
# Without it, dictation falls back to WhisperKit turbo after you stop speaking.
#
# ~1 GB on disk (torch). The weights are gated on Hugging Face: accept the terms at
# https://huggingface.co/paxalabs/paxa-poopeyasr-50m and log in (`hf auth login`) first.
# Rerunning is safe: it reuses the venv and skips files already downloaded.

set -euo pipefail

DEST="$HOME/Library/Application Support/dev.fluke.meeting/PoopeyASR"
PYTHON_BIN="${PYTHON_BIN:-python3.11}"
PACKAGE="paxa-poopeyasr==0.3.0"   # the version the sidecar protocol was tested against

if ! command -v "$PYTHON_BIN" >/dev/null 2>&1; then
    echo "Need $PYTHON_BIN. Install via: brew install python@3.11" >&2
    exit 1
fi

mkdir -p "$DEST"
if [ ! -x "$DEST/venv/bin/python" ]; then
    "$PYTHON_BIN" -m venv "$DEST/venv"
fi
PY="$DEST/venv/bin/python"

"$PY" -m pip install --quiet --upgrade pip
"$PY" -m pip install --quiet "$PACKAGE"

echo "Downloading int8 weights..."
"$PY" -I - "$DEST/model" <<'PYEOF'
import sys
from huggingface_hub import snapshot_download
try:
    snapshot_download("paxalabs/paxa-poopeyasr-50m",
                      allow_patterns=["config.json", "model.int8.safetensors"], local_dir=sys.argv[1])
except Exception as e:
    sys.exit("Download failed (%s). Accept the terms at https://huggingface.co/paxalabs/paxa-poopeyasr-50m, "
             "then run `hf auth login` and rerun this script." % e)
PYEOF

echo "Checking the model loads..."
"$PY" -I -c 'import sys, poopeyasr; poopeyasr.load(model=sys.argv[1], weights="int8")' "$DEST/model"

echo "PoopeyASR ready at $DEST"
echo "Double-tap Ctrl to dictate. Settings > Dictation > Engine: PoopeyASR."
